#!/bin/bash
# VMM engine/build tool.  CLI: tools/build.sh --help.
# Metadata lives in the VMM_* headers and artifact recipes.

set -eu

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SELF_DIR/.." && pwd)"
CONF="$SELF_DIR/upstreams.conf"
PATCH_ROOT="$ROOT/patches"
TOOL_ROOT="$ROOT/tools"
ARTIFACT_ROOT="$ROOT/share/artifacts"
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

# Print every value of KEY from the leading comment block of FILE.
# Artifacts use the same leading-comment headers as patches/tools, so one
# field reader serves all three.  VMM_OUT/VMM_ROM are repo-relative paths.
root_field() {
    local root="$1" ext="$2" label="$3" name="${4:-}" key="${5:-}" file
    file="$root/$name.$ext"
    [ -f "$file" ] || die "unknown $label '$name'"
    header_field "$file" "$key"
}

artifact_field() {
    root_field "$ARTIFACT_ROOT" art artifact "${1:-}" "${2:-}"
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

# The record shared by patches, tools and build modes:
#   KIND|PAGE|FLAG|NAME|DESC|SECTION|DEPS|PATH|TICK|POST|SUDO
# Strings first, booleans last, SUDO last so every row ends in a fixed word.
# KIND and PATH are derived; the rest come from the leading header block.

unit_emit() {
    local kind="$1" page="$2" flag="$3" name="$4" desc="$5"
    local section="$6" deps="$7" path="$8" tick="$9" post="${10}" sudo="${11}"
    local f
    for f in "$kind" "$page" "$flag" "$name" "$desc" "$section" "$deps" \
             "$path" "$tick" "$post" "$sudo"; do
        case "$f" in *"|"*) die "record field contains '|': $f" ;; esac
    done
    printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
        "$kind" "$page" "$flag" "$name" "$desc" "$section" "$deps" \
        "$path" "$tick" "$post" "$sudo"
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
    local dir="$root/$page" f flag name desc section hpage deps tick post sudo rel
    local -A seen=()
    [ -n "$page" ] || die "unit_scan_page: empty page"
    [ -d "$dir" ] || return 0
    while IFS= read -r f; do
        flag=$(header_field "$f" VMM_FLAG)
        name=$(header_field "$f" VMM_NAME)
        desc=$(header_field "$f" VMM_DESC)
        # A file missing the mandatory fields is skipped, not fatal.
        [ -n "$flag" ] && [ -n "$name" ] && [ -n "$desc" ] || continue
        section=$(header_field "$f" VMM_SECTION)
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
        unit_emit "$kind" "$page" "$flag" "$name" "$desc" "$section" \
            "$deps" "$rel" "$tick" "$post" "$sudo"
    done < <(find "$dir" -maxdepth 1 -type f \
        \( -name '*.patch' -o -name '*.sh' \) -print | LC_ALL=C sort)
}

# One scanner per kind; page filtering happens in unit_row.  --list keeps the
# old patch/tool view because install.sh consumes it as a selectable menu.

# Link targets are engine data, resolved here so the UI never names a tag.
ovmf_find_path() {
    local f
    for f in "$@"; do
        [ -f "$f" ] && { printf '%s' "$f"; return 0; }
    done
}

ovmf_find_code() { ovmf_find_path "${OVMF_CODE_PATHS[@]}"; }
ovmf_find_vars() { ovmf_find_path "${OVMF_VARS_PATHS[@]}"; }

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
        unit_emit bin "$page" "$flag" "$name" "$desc" "" "" \
            "$(bin_inputs "$page" "$pathkind")" no no no
    done < <(list_builds "$page")
}

# Every unit, grouped by page: engine bins then patches, then host, then after.
unit_list() {
    local page
    while IFS='|' read -r _ page _; do
        [ -n "$page" ] || continue
        bin_scan "$page"
        unit_scan_page patch "$page" "$PATCH_ROOT"
    done < <(list_engines)
    unit_scan_page tool host "$TOOL_ROOT"
    unit_scan_page tool after "$TOOL_ROOT"
}

# One field lookup for any record kind/page/flag.  The scanners are the only
# place that knows where a kind's metadata lives; deps_abs canonicalises bare
# flags to page:flag without changing what --list-patches prints.
unit_row() {
    local kind="$1" page="$2" want="$3" field="$4"
    local out k pg flag name desc section deps path tick post sudo
    local oldifs d
    [ "$kind" = patch ] || return 0
    out=$(unit_scan_page patch "$page" "$PATCH_ROOT") || exit 1
    [ -n "$out" ] || return 0
    while IFS='|' read -r k pg flag name desc section deps path tick post sudo; do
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
            kind|page|flag|name|desc|section|deps|path|tick|post|sudo)
                printf '%s\n' "${!field}" ;;
            *) die "unknown record field '$field'" ;;
        esac
        return 0
    done <<< "$out"
    return 0
}


# Full dependency list in page:flag form from the patch header.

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

# Resolve same-page patch flags in dependency order for the patcher and stamp.
patch_expand() {
    local eng="$1" g="$2" dep
    [ -n "${seen[$g]:-}" ] && return 0
    seen[$g]=1
    [ -n "$(patch_rel "$eng" "$g")" ] ||
        die "unknown $eng patch flag '$g'"
    while IFS= read -r dep; do
        [ -n "$dep" ] || continue
        case "$dep" in
            *:*)
                if [ "${dep%%:*}" = "$eng" ]; then
                    patch_expand "$eng" "${dep#*:}"
                fi ;;
            *) patch_expand "$eng" "$dep" ;;
        esac
    done < <(unit_row patch "$eng" "$g" deps_abs)
    out+=("$g")
}

patch_resolve() {
    local eng="$1"; shift
    local -A seen=()
    local -a out=()
    local x g oldifs
    for x in "$@"; do
        oldifs="$IFS"; IFS=','
        for g in $x; do
            [ -n "$g" ] || continue
            patch_expand "$eng" "$g"
        done
        IFS="$oldifs"
    done
    [ "${#out[@]}" -gt 0 ] && printf '%s\n' "${out[@]}"
}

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
source_archive() {
    local eng="$1" allow_file="${2:-0}" lock lock_file file
    lock=$(conf_get "$eng" lock 2>/dev/null || true)
    [ -n "$lock" ] || return 1
    lock_file=$(conf_get "$eng" lock_file 2>/dev/null || true)
    if [ -z "$lock_file" ] && [ "$allow_file" = 1 ]; then
        file=$(conf_get "$eng" file 2>/dev/null || true)
        [ -n "$file" ] && lock_file=$(basename "$file")
    fi
    [ -n "$lock_file" ] || lock_file="$lock.tar.gz"
    printf '%s\n' "$VMM_BUILD/downloads/$lock_file"
}

source_untar() {
    local tar="$1" tree="$2" reset="${3:-0}"
    [ "$reset" = 1 ] && rm -rf "$tree"
    mkdir -p "$tree"
    tar xf "$tar" -C "$tree" --strip-components=1
    git init -q "$tree"
}

source_ensure() {
    local eng="$1" tree="$2" tar
    [ -d "$tree" ] && return 0
    tar=$(source_archive "$eng" 1) || return 0
    if [ -f "$tar" ]; then
        note "$eng: restoring source from $(basename "$tar")"
        source_untar "$tar" "$tree" 0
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
    local eng="$1" tree="$2" tar
    tar=$(source_archive "$eng" 0) || return 0
    [ -f "$tar" ] || return 0
    note "$eng: resetting source from $(basename "$tar")"
    source_untar "$tar" "$tree" 1
}

# Build/fetch share/artifacts/<name>.art and print its path.
vendor_artifact() {
    local name="${1:-}" out="${2:-}" key="${3:-}" cmd cache
    cmd=$(artifact_field "$name" VMM_CMD)
    [ -n "$cmd" ] || die "$name: VMM_CMD is required"
    declare -F "$cmd" >/dev/null || die "$name: no build function '$cmd'"
    [ -n "$out" ] || out=$(artifact_out "$name")
    cache=$(artifact_field "$name" VMM_CACHE)
    case "${cache:-path}" in
        path)
            if [ -f "$out" ]; then printf '%s\n' "$out"; return 0; fi
            ;;
        hash)
            if [ -f "$out" ] && [ "$(cat "$out.md5" 2>/dev/null)" = "$key" ]; then
                printf '%s\n' "$out"
                return 0
            fi
            ;;
        *) die "$name: unknown VMM_CACHE '$cache'" ;;
    esac
    VMM_ARTIFACT="$name" VMM_ARTIFACT_OUT="$out" VMM_ARTIFACT_KEY="$key" \
        "$cmd" || die "$name: build step '$cmd' failed"
    [ -f "$out" ] || die "$name: build step did not produce $out"
    if [ "${cache:-path}" = hash ]; then
        mkdir -p "$(dirname "$out")"
        printf '%s\n' "$key" > "$out.md5"
    fi
    printf '%s\n' "$out"
}

# External VMM_SOURCE repositories are part of a patch unit's identity.
patch_source_ref() {
    local file="$1" skey
    skey=$(header_field "$file" VMM_SOURCE)
    [ -n "$skey" ] || return 0
    printf '%s %s\n' "$skey" "$(conf_get "$skey" lock 2>/dev/null || true)"
}

# Hash a resolved patch set: the same key for a tree stamp or a vendor cache.
patchset_hash() {
    local eng="$1"; shift
    local g rel moddir src_ref
    for g in "$@"; do
        rel=$(patch_rel "$eng" "$g") || die "$eng/$g: unknown patch"
        printf '%s %s\n' "$g" "$(md5sum "$ROOT/$rel" | cut -d" " -f1)"
        src_ref=$(patch_source_ref "$ROOT/$rel")
        [ -n "$src_ref" ] && printf 'source %s\n' "$src_ref"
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

# Copy VMM_INSTALL helper modules after the engine installs its target.
patch_install_extra() {
    local eng="${1:-}"; shift || true
    local -a flags=()
    local g rel file line src dest destroot
    destroot="${VMM_TARGET:?}/share/virt-manager"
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
        done < <(header_field_all "$file" VMM_INSTALL)
    done
}

# Artifact units keep their own entry point so the existing environment
# overrides (VMM_DXVK_TARBALL, VMM_REIMS_TARBALL, ...) stay in one place.
artifact_run() {
    local name="$1" run
    run=$(artifact_field "$name" VMM_RUN)
    [ -n "$run" ] || run=vendor_artifact
    declare -F "$run" >/dev/null || die "$name: no runner '$run'"
    "$run"
}


list_engines() {
    printf 'qemu|qemu|qemu\n'
    printf 'virtmgr|virt-manager|vm\n'
    printf 'ovmf|ovmf|ovmf\n'
}

list_builds() {
    case "${1:-}" in
        qemu)
            printf 'compile|Compile from upstream|(Recommended) Builds self-contained QEMU with selected patches|-\n'
            printf 'link|Link existing binary|Reuse system QEMU. No patches, virgl profile or vmvga|path\n'
            printf 'skip|Do not compile|Skip QEMU install. Launcher falls back to PATH|-\n'
            ;;
        virt-manager)
            printf 'compile|Compile from upstream|(Recommended) Builds pre-patched virt-manager fork with selected UI patches|-\n'
            printf 'link|Link existing binary|Reuse installed virt-manager. No patches applied|path\n'
            printf 'skip|Do not compile|Skip virt-manager install. Use host application instead|-\n'
            ;;
        ovmf)
            printf 'pull|Pull pre-patched binaries|(Recommended) Uses pre-patched silent images bundled with this repository|-\n'
            printf 'compile|Compile from upstream|Builds edk2 from QEMU tarball. Works without QEMU build|-\n'
            printf 'link|Link existing CODE + VARS|Symlinks installed CODE/VARS pair from host|path2\n'
            printf 'skip|Do not install firmware|Leaves firmware handling to host or domain XML|-\n'
            ;;
        *) die "unknown engine '${1:-}'" ;;
    esac
}

sanitize_cflags() {
    local expr='s/-fno-diagnostics-show-caret//g; s/-fno-diagnostics-show-source-lines//g; s/-fno-diagnostics-show-event-links//g'
    VMM_CFLAGS=$(printf '%s' "${VMM_CFLAGS:-}" | sed "$expr")
    VMM_CXXFLAGS=$(printf '%s' "${VMM_CXXFLAGS:-}" | sed "$expr")
}

# The wrapper resolves runtime overrides and the versioned artifact path;
# vendor_artifact owns the cache check and calls the declared build step only
# when the artifact is stale.
do_dxvk() {
    local lock build_dir out url ver
    if [ -n "${VMM_DXVK_TARBALL:-}" ]; then
        [ -f "$VMM_DXVK_TARBALL" ] ||
            die "no such tarball: $VMM_DXVK_TARBALL"
        printf '%s\n' "$VMM_DXVK_TARBALL"
        return 0
    fi
    : "${VMM_SRC:?VMM_SRC is not set}"
    lock="${VMM_DXVK_LOCK:-$(conf_get dxvk-native lock)}"
    build_dir="${VMM_BUILD:?VMM_BUILD is not set}"
    [ -n "$lock" ] || die "dxvk-native lock missing (use --update)"
    ver="${lock#v}"
    # Prefer the vendored prebuilt tarball: the locally built dxvk-native
    # has a different ABI/build and wedges vmvga's D3D9 path at boot.
    out=$(artifact_out dxvk-native "$ver")
    [ -f "$out" ] || out="$build_dir/downloads/dxvk-native-$ver.tar.gz"
    url="${VMM_DXVK_URL:-$(conf_get dxvk-native url)}"
    [ -n "$url" ] || die "no dxvk-native URL (set VMM_DXVK_URL or edit upstreams.conf)"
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
    patches="${VMM_REIMS_PATCHES:-reims-gtk}"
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
    patches="${VMM_REIMS_PATCHES:-reims-gtk}"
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
    local virgl vtarget vbuild vreal jobs
    : "${VMM_SRC:?VMM_SRC is not set}"
    : "${VMM_BUILD:?VMM_BUILD is not set}"
    virgl="${VMM_VIRGL_SRC:-$VMM_SRC/virglrenderer}"
    vtarget="$VMM_BUILD/virgl-target"
    vbuild="$VMM_BUILD/virgl-build"
    [ -d "$virgl" ] || die "missing virglrenderer source: $virgl"
    vreal="$(cd "$virgl" && pwd)"
    jobs="${VMM_JOBS:-$(nproc 2>/dev/null || echo 4)}"

    note "virglrenderer"
    if [ ! -f "$vtarget/lib/x86_64-linux-gnu/pkgconfig/virglrenderer.pc" ] ||
       [ "$(cat "$vtarget/.vmm-source" 2>/dev/null)" != "$vreal" ] ||
       [ "$(cat "$vtarget/.vmm-target" 2>/dev/null)" != "$vtarget" ]; then
        rm -rf "$vbuild" "$vtarget"
        mkdir -p "$vtarget"
        CFLAGS="$VMM_CFLAGS" CXXFLAGS="$VMM_CXXFLAGS" \
        meson setup "$vbuild" "$virgl" \
            --prefix="$vtarget" --buildtype=release -Dvenus=true
        CFLAGS="$VMM_CFLAGS" CXXFLAGS="$VMM_CXXFLAGS" \
        ninja -C "$vbuild" -j "$jobs"
        CFLAGS="$VMM_CFLAGS" CXXFLAGS="$VMM_CXXFLAGS" \
        ninja -C "$vbuild" install
        printf '%s\n' "$vreal" > "$vtarget/.vmm-source"
        printf '%s\n' "$vtarget" > "$vtarget/.vmm-target"
    fi
    export PKG_CONFIG_PATH="$vtarget/lib/x86_64-linux-gnu/pkgconfig:$vtarget/lib/pkgconfig:${PKG_CONFIG_PATH:-}"
    export LDFLAGS="-L$vtarget/lib/x86_64-linux-gnu -L$vtarget/lib ${LDFLAGS:-}"
    export CPPFLAGS="-I$vtarget/include ${CPPFLAGS:-}"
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

# Generic GTK/Vulkan presenter library used by the common direct-scanout
# patches. It reuses the upstream presenter crates from the pinned Reims tree
# but is built and packaged as its own qemu-gtk artifact and API.
do_qemu_gtk_vendored() {
    local lock out reims_lock gtk want
    : "${VMM_SRC:?VMM_SRC is not set}"
    : "${VMM_BUILD:?VMM_BUILD is not set}"
    lock=$(conf_get gtkkit lock)
    reims_lock=$(conf_get reims lock)
    [ -n "$lock" ] || die "gtkkit lock missing (use --update)"
    [ -n "$reims_lock" ] || die "reims lock missing (use --update)"
    out="${VMM_QEMU_GTK_TARBALL:-$(artifact_out qemu-gtk)}"
    if [ -n "${VMM_QEMU_GTK_TARBALL:-}" ]; then
        [ -f "$VMM_QEMU_GTK_TARBALL" ] ||
            die "no such tarball: $VMM_QEMU_GTK_TARBALL"
        printf '%s\n' "$VMM_QEMU_GTK_TARBALL"
        return 0
    fi
    gtk=$(source_checkout gtkkit) || die "gtkkit checkout failed"
    want=$({
        printf 'gtkkit %s\n' "$lock"
        printf 'reims %s\n' "$reims_lock"
        ( cd "$gtk/patches/qemu-gtk" &&
          find . -type f -print0 | LC_ALL=C sort -z |
              xargs -0 -r md5sum )
    } | LC_ALL=C sort | md5sum | cut -d' ' -f1)
    vendor_artifact qemu-gtk "$out" "$want"
}

artifact_build_qemu_gtk() {
    local src lock build_dir out url stage pc gtk
    : "${VMM_SRC:?VMM_SRC is not set}"
    src="${VMM_REIMS_SRC:-$VMM_SRC/reims}"
    lock="${VMM_REIMS_LOCK:-$(conf_get reims lock)}"
    build_dir="${VMM_BUILD:?VMM_BUILD is not set}"
    [ -n "$lock" ] || die "reims lock missing (use --update)"
    out="${VMM_ARTIFACT_OUT:?VMM_ARTIFACT_OUT is not set}"
    url="${VMM_REIMS_URL:-$(conf_get reims url)}"
    [ -n "$url" ] || die "no reims URL (set VMM_REIMS_URL or edit upstreams.conf)"
    gtk=$(source_checkout gtkkit) || die "gtkkit checkout failed"
    if [ ! -d "$src/.git" ]; then
        [ "${VMM_OFFLINE:-0}" = 1 ] &&
            die "presenter source missing at $src (offline)"
        note "clone reims $lock"
        rm -rf "$src"
        mkdir -p "$(dirname "$src")"
        git clone --quiet "$url" "$src" || die "reims clone failed"
    fi
    ( cd "$src" && git checkout --quiet --force "$lock" ) ||
        die "reims checkout $lock failed"
    rm -f "$src/.vmm-patched"
    "$gtk/apply-presenter.sh" "$src" || die "qemu-gtk presenter patch failed"

    note "build qemu-gtk Rust presenter library $lock"
    ( cd "$src" && CARGO_PROFILE_RELEASE_DEBUG=false \
        cargo build --release --locked -p qemu-gtk ) ||
        die "qemu-gtk build failed"
    stage="$build_dir/qemu-gtk-out"
    rm -rf "$stage"
    mkdir -p "$stage/lib/pkgconfig" "$stage/include"
    cp -a "$src/target/release/libqemu_gtk.so" "$stage/lib/" ||
        die "qemu-gtk library missing"
    if command -v patchelf >/dev/null 2>&1; then
        patchelf --set-soname libqemu_gtk.so "$stage/lib/libqemu_gtk.so" ||
            die "cannot set qemu-gtk soname"
    fi
    cp -a "$src/crates/qemu-gtk/include/qemu_gtk.h" "$stage/include/" ||
        die "qemu_gtk.h missing"
    pc="$stage/lib/pkgconfig/qemu-gtk.pc"
    cat > "$pc" <<'EOF'
# Written for the QEMU GTK presenter.
prefix=${pcfiledir}/../..
libdir=${prefix}/lib
includedir=${prefix}/include

Name: qemu-gtk
Description: Generic Vulkan GTK dma-buf presenter for QEMU scanouts
Version: 0.1.0
Libs: -L${libdir} -lqemu_gtk
Cflags: -I${includedir}
EOF
    mkdir -p "$(dirname "$out")"
    tar czf "$out" -C "$stage" . || die "qemu-gtk package missing"
    rm -rf "$stage"
}

stage_qemu_gtk() {
    local vendor stage
    vendor=$(artifact_out qemu-gtk)
    [ -f "$vendor" ] || die "qemu-gtk vendor tarball missing: $vendor"
    stage="$VMM_BUILD/qemu-gtk"
    rm -rf "$stage"
    mkdir -p "$stage"
    vmm_extract_tar "$vendor" "$stage" 0
    export PKG_CONFIG_PATH="$stage/lib/pkgconfig:${PKG_CONFIG_PATH:-}"
    export LDFLAGS="-L$stage/lib ${LDFLAGS:-}"
    export CPPFLAGS="-I$stage/include ${CPPFLAGS:-}"
    note "qemu-gtk presenter lib staged at $stage"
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
    local target="$VMM_TARGET" build="${VMM_BUILD:-}" mode="${VMM_OVMF_MODE:-skip}"
    local code="${VMM_OVMF_CODE:-}" vars="${VMM_OVMF_VARS:-}"
    case "$mode" in
        build)
            [ -d "$build/ovmf" ] || die "built OVMF images missing from $build/ovmf"
            note "installing built OVMF"
            mkdir -p "$target/share/firmware/OVMF"
            cp -a "$build/ovmf/." "$target/share/firmware/OVMF/"
            vmm_link_or_copy OVMF_CODE_4M.secboot.fd \
                "$target/share/firmware/OVMF/OVMF_CODE_4M.ms.fd"
            ;;
        bundle)
            if [ -d "$ROOT/share/firmware" ]; then
                mkdir -p "$target/share/firmware"
                cp -a "$ROOT/share/firmware/." "$target/share/firmware/"
            else
                warn "bundled firmware missing from $ROOT/share/firmware"
            fi
            ;;
        link)
            note "linking OVMF from $code and $vars"
            mkdir -p "$target/share/firmware/OVMF"
            vmm_link_or_copy "$code" "$target/share/firmware/OVMF/OVMF_CODE_4M.fd"
            vmm_link_or_copy "$vars" "$target/share/firmware/OVMF/OVMF_VARS_4M.fd"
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
        out="$VMM_TARGET/libexec/${name}-embed-shim.so"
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
    local patches="${1:-}" qsrc reims=0 gtk_scanout=0
    : "${VMM_TARGET:?VMM_TARGET is not set}"
    : "${VMM_SRC:?VMM_SRC is not set}"
    : "${VMM_BUILD:?VMM_BUILD is not set}"
    qsrc="${VMM_QEMU_SRC:-$VMM_SRC/qemu-$(conf_get qemu lock)}"
    local -a resolved=()
    # QEMU is always configured with virglrenderer and Venus enabled; dxvk
    # libraries are only needed when one of the vmvga-capable patches is on.
    local flag need_virgl=1 need_dxvk=0
    while IFS= read -r flag; do
        [ -n "$flag" ] && resolved+=("$flag")
    done < <(patch_resolve qemu "$patches")
    for flag in "${resolved[@]}"; do
        case "$flag" in
            reims) reims=1 ;;
            gtk-scanout) gtk_scanout=1 ;;
            gtk-egl|spice-gl|reims-gtk|vmvga)
                need_dxvk=1 ;;
        esac
    done
    VMM_TARGET="${VMM_TARGET%/}"

    sanitize_cflags
    local jobs="${VMM_JOBS:-$(nproc 2>/dev/null || echo 4)}"
    local vtarget="$VMM_BUILD/virgl-target"
    local reims_stage="$VMM_BUILD/reims"
    local gtk_stage="$VMM_BUILD/qemu-gtk"
    local stage="$VMM_BUILD/dxvk"
    local qbuild="$VMM_BUILD/qemu-build"
    local qreal

    mkdir -p "$VMM_BUILD" "$vtarget" "$VMM_TARGET"
    if [ ! -f "$qsrc/configure" ]; then
        rm -rf "$qsrc"
        source_ensure qemu "$qsrc"
    fi
    [ -f "$qsrc/configure" ] || die "missing QEMU source: $qsrc"
    qreal="$(cd "$qsrc" && pwd)"

    if [ "$need_virgl" = 1 ]; then
        [ -d "$VMM_SRC/virglrenderer" ] ||
            source_ensure virglrenderer "$VMM_SRC/virglrenderer"
        stage_virgl
    fi
    if [ "$need_dxvk" = 1 ]; then
        do_dxvk >/dev/null
        stage_dxvk
    fi
    if [ "$reims" = 1 ]; then
        do_reims_vendored >/dev/null
        stage_reims
    fi
    if [ "$gtk_scanout" = 1 ]; then
        do_qemu_gtk_vendored >/dev/null
        stage_qemu_gtk
    fi
    patch_apply qemu "$qsrc" "$patches"

    note "qemu configure (-Dsdl=disabled)"
    # Build against a neutral /usr root, then install via DESTDIR into the
    # relocatable target.  QEMU's get_relocated_path() maps its compiled paths
    # relative to the executable, so moving/renaming the target needs no ELF
    # path rewriting and no build-machine path is embedded in the binaries.
    local qemu_install_flags="--prefix=/usr --bindir=bin --libexecdir=libexec --datadir=share --sysconfdir=etc --localstatedir=var --libdir=lib --includedir=include --mandir=share/man"
    local qemu_conf_flags="--enable-gtk --enable-opengl --enable-virglrenderer --enable-spice \
        --disable-sdl --disable-docs --disable-werror"
    if [ "$reims" = 1 ]; then
        qemu_conf_flags="$qemu_conf_flags -Dreims_vgpu=enabled"
    fi
    if [ "$gtk_scanout" = 1 ]; then
        qemu_conf_flags="$qemu_conf_flags -Dqemu_gtk=enabled"
    fi
    local qemu_flags="$qemu_install_flags $qemu_conf_flags"
    if [ -f "$qbuild/build.ninja" ] &&
       { [ "$(cat "$qbuild/.vmm-target" 2>/dev/null)" != "$VMM_TARGET" ] ||
         [ "$(cat "$qbuild/.vmm-source" 2>/dev/null)" != "$qreal" ] ||
         [ "$(cat "$qbuild/.vmm-flags" 2>/dev/null)" != "$qemu_flags" ]; }; then
        note "qemu build settings changed; reconfiguring"
        rm -rf "$qbuild"
    fi
    if [ ! -f "$qbuild/build.ninja" ]; then
        mkdir -p "$qbuild"
        ( cd "$qbuild" && CFLAGS="$VMM_CFLAGS" CXXFLAGS="$VMM_CXXFLAGS" \
            "$qsrc/configure" \
            $qemu_install_flags \
            --target-list=x86_64-softmmu \
            $qemu_conf_flags )
        printf '%s\n' "$VMM_TARGET" > "$qbuild/.vmm-target"
        printf '%s\n' "$qreal" > "$qbuild/.vmm-source"
        printf '%s\n' "$qemu_flags" > "$qbuild/.vmm-flags"
    fi
    CFLAGS="$VMM_CFLAGS" CXXFLAGS="$VMM_CXXFLAGS" \
    ninja -C "$qbuild" -j "$jobs"
    local qemu_dest="$VMM_BUILD/qemu-dest"
    rm -rf "$qemu_dest"
    CFLAGS="$VMM_CFLAGS" CXXFLAGS="$VMM_CXXFLAGS" \
    DESTDIR="$qemu_dest" ninja -C "$qbuild" install
    [ -d "$qemu_dest/usr" ] || die "qemu install tree missing at $qemu_dest/usr"
    mkdir -p "$VMM_TARGET"
    cp -a "$qemu_dest/usr/." "$VMM_TARGET/"
    rm -rf "$qemu_dest"

    if [ "$reims" = 1 ]; then
        note "reims-vgpu runtime libs"
        mkdir -p "$VMM_TARGET/lib" "$VMM_TARGET/lib/pkgconfig" \
                 "$VMM_TARGET/include" "$VMM_TARGET/bin" "$VMM_TARGET/share/firmware"
        cp -a "$reims_stage"/lib/libreims_vgpu.a "$reims_stage"/lib/libreims_vgpu.so \
              "$VMM_TARGET/lib/"
        cp -a "$reims_stage"/lib/pkgconfig/reims-vgpu.pc "$VMM_TARGET/lib/pkgconfig/"
        cp -a "$reims_stage"/include/reims_vgpu.h "$VMM_TARGET/include/"
        cp -a "$reims_stage"/bin/reims-vgpu-compile "$VMM_TARGET/bin/"
        cp -a "$(artifact_rom reims)" "$VMM_TARGET/share/firmware/"
    fi
    if [ "$gtk_scanout" = 1 ]; then
        note "qemu-gtk runtime libs"
        mkdir -p "$VMM_TARGET/lib" "$VMM_TARGET/lib/pkgconfig" "$VMM_TARGET/include"
        cp -a "$gtk_stage"/lib/libqemu_gtk.so "$VMM_TARGET/lib/"
        cp -a "$gtk_stage"/lib/pkgconfig/qemu-gtk.pc "$VMM_TARGET/lib/pkgconfig/"
        cp -a "$gtk_stage"/include/qemu_gtk.h "$VMM_TARGET/include/"
    fi

    note "runtime libs"
    mkdir -p "$VMM_TARGET/lib" "$VMM_TARGET/libexec"
    cp -a "$vtarget"/lib/x86_64-linux-gnu/libvirglrenderer.so* "$VMM_TARGET/lib/"
    cp -a "$vtarget"/libexec/. "$VMM_TARGET/libexec/"
    if [ "$need_dxvk" = 1 ]; then
        cp -a "$stage"/usr/lib/libdxvk_*.so* "$VMM_TARGET/lib/" 2>/dev/null ||
            cp -a "$stage"/usr/lib/libdxvk_*.so* "$VMM_TARGET/lib64/" ||
            die "dxvk runtime libs missing"
    fi

    note "rpath"
    local bin
    for bin in "$VMM_TARGET/bin/qemu-system-x86_64" \
               "$VMM_TARGET/libexec/virgl_render_server"; do
        [ -f "$bin" ] || continue
        patchelf --set-rpath '$ORIGIN/../lib:$ORIGIN/../lib/x86_64-linux-gnu' "$bin"
    done

    note "checks"
    "$VMM_TARGET/bin/qemu-system-x86_64" -version
    "$VMM_TARGET/bin/qemu-system-x86_64" -L "$VMM_TARGET/share/qemu" \
        -device virtio-vga-gl,help | grep -q venus

    note "profile installed at $VMM_TARGET"
}

do_vm() {
    local patches="${1:-}" src build_dir
    : "${VMM_TARGET:?VMM_TARGET is not set}"
    : "${VMM_SRC:?VMM_SRC is not set}"
    : "${VMM_BUILD:?VMM_BUILD is not set}"
    src="${VMM_VM_SRC:-$VMM_SRC/virt-manager-$(conf_get virt-manager lock)}"
    build_dir="$VMM_BUILD/vm-build"
    local jobs="${VMM_JOBS:-$(nproc 2>/dev/null || echo 4)}"
    source_ensure virt-manager "$src"
    [ -d "$src" ] || die "missing virt-manager source: $src"
    patch_apply virt-manager "$src" "$patches"

    if [ -f "$build_dir/build.ninja" ]; then
        if ! meson setup --reconfigure "$build_dir" "$src" \
                --prefix="$VMM_TARGET" --buildtype=release -Dtests=disabled; then
            note "stale virt-manager build dir; recreating"
            rm -rf "$build_dir"
        fi
    fi
    if [ ! -f "$build_dir/build.ninja" ]; then
        meson setup "$build_dir" "$src" \
            --prefix="$VMM_TARGET" --buildtype=release -Dtests=disabled ||
            die "meson setup failed"
    fi

    CFLAGS="${VMM_CFLAGS:-}" CXXFLAGS="${VMM_CXXFLAGS:-}" \
        ninja -C "$build_dir" -j "$jobs" || die "ninja build failed"
    CFLAGS="${VMM_CFLAGS:-}" CXXFLAGS="${VMM_CXXFLAGS:-}" \
        ninja -C "$build_dir" install || die "ninja install failed"

    patch_install_extra virt-manager "$patches"
    note "virt-manager installed to $VMM_TARGET"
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

    patch_apply ovmf "$src" "$patches"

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
    # Newer edk2 dropped GCC5 and uses GCC; support both snapshots.
    local tc=GCC
    grep -q '^[[:space:]]*DEBUG_GCC_' "$tools_def" || tc=GCC5
    if ! grep -qE "^[[:space:]]*(DEBUG|RELEASE|NOOPT)_${tc}_[A-Z0-9_]*_CC_FLAGS *=.*-std=gnu17" "$tools_def"; then
        sed -i "/^[[:space:]]*\(DEBUG\|RELEASE\|NOOPT\)_${tc}_[A-Z0-9_]*_CC_FLAGS *=/ s/$/ -std=gnu17 -Wno-error/" "$tools_def"
    fi
    local build="$src/BaseTools/BinWrappers/PosixLike/build"
    local fv="$src/Build/OvmfX64/RELEASE_${tc}/FV"

    build_one() {
        local name="$1" code="$2" vars="$3"; shift 3
        note "$name"
        rm -rf "$src/Build/OvmfX64"
        ( cd "$src" && "$build" -a X64 -t "$tc" -b RELEASE \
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
    local eng="${1:-}" patches="${2:-}" stamp wanted g rel lock moddir src_ref
    : "${VMM_TARGET:?VMM_TARGET is not set}"
    stamp="$VMM_TARGET/.vmm-build-$eng"

    # Identity of this build: engine, requested flags, patch contents and the
    # upstream lock.  No target path, so a moved target keeps its stamp.
    case "$eng" in
        qemu|ovmf) lock=$(conf_get qemu lock) ;;
        virt-manager) lock=$(conf_get virt-manager lock) ;;
        *) lock="" ;;
    esac
    wanted=$(printf '%s\n%s\n%s\n' "$eng" "$patches" "$lock")
    for g in $(patch_resolve "$eng" "$patches"); do
        rel=$(patch_rel "$eng" "$g")
        [ -f "$ROOT/$rel" ] && wanted="$wanted $(md5sum "$ROOT/$rel" | cut -d' ' -f1)"
        src_ref=$(patch_source_ref "$ROOT/$rel")
        [ -n "$src_ref" ] && wanted="$wanted $src_ref"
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
                qemu) [ -x "$VMM_TARGET/bin/qemu-system-x86_64" ] ;;
                virt-manager) [ -x "$VMM_TARGET/bin/virt-manager" ] &&
                    [ -f "$VMM_TARGET/share/virt-manager/virtManager/virtmanager.py" ] ;;
                ovmf) [ -f "$VMM_TARGET/share/firmware/OVMF/OVMF_CODE_4M.fd" ] &&
                    [ -f "$VMM_TARGET/share/firmware/OVMF/OVMF_VARS_4M.fd" ] ;;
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
    printf '%s\n' "$wanted" > "$stamp"
}

case "${1:-}" in
    --list)         unit_list ;;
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
    qemu-gtk-vendored) do_qemu_gtk_vendored ;;
    artifact) artifact_run "${2:-}" ;;
    ""|-h|--help) build_usage ;;
    *) die "unknown command: $1" ;;
esac
