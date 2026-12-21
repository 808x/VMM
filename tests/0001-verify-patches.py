#!/usr/bin/env python3
"""Replay the QEMU patch stack onto a pristine tree and report conflicts.

Usage:
    tests/0001-verify-patches.py TARBALL [--compare DIR] [--work DIR] [--keep]

Applies patches/qemu/* in filename order (the .sh wrappers run in place and
pull their VMM_SOURCE checkout), installs each patch's module tree
(VMM_MODULES header, or the default <patchedir>/modules/<stem>), and prints
a per-patch failure count.  --compare diffs the result against a reference
tree (for the locked upstream, where the replay should reproduce the build
tree exactly).

VMM_SOURCE checkouts are read from $VMM_<NAME>_SRC (for example
VMM_HIDKIT_SRC or VMM_GTKKIT_SRC) or $VMM_SRC_DIR/<name>, then src/<name> and archive/src/<name>.
"""

import argparse
import glob
import os
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PATCH_DIR = os.path.join(ROOT, 'patches', 'qemu')
IGNORED = ('__pycache__', '.git', '.vmm-patched', '.qemu-gtkkit', 'scratch')


def read(path):
    return open(path, encoding='utf-8', errors='replace').read()


def header_field(patch, key):
    m = re.search(r'(?m)^#\s*' + re.escape(key) + r':\s*(\S.*?)\s*$',
                  read(patch))
    return m.group(1) if m else ''


def module_dir(patch):
    mod = header_field(patch, 'VMM_MODULES')
    if mod:
        return os.path.join(ROOT, mod)
    stem = os.path.basename(patch)[:-6]
    return os.path.join(os.path.dirname(patch), 'modules', stem)


def source_dir(key):
    env = 'VMM_' + re.sub(r'[^A-Za-z0-9]+', '_', key).upper() + '_SRC'
    src_root = os.environ.get('VMM_SRC_DIR') or os.path.join(ROOT, 'src')
    candidates = [
        os.environ.get(env),
        os.path.join(src_root, key),
        os.path.join(ROOT, 'src', key),
        os.path.join(ROOT, 'archive', 'src', key),
    ]
    for path in candidates:
        if path and os.path.isdir(path):
            return os.path.abspath(path)
    sys.exit('%s: missing source checkout; set %s or clone into %s'
             % (key, env, os.path.join(src_root, key)))


def apply_patch(tree, patch):
    """Apply one .patch file the same way tools/build.sh does: whole-file
    git apply first, then the context-style GNU patch fallback."""
    name = os.path.basename(patch)
    r = subprocess.run(['git', 'apply', '--whitespace=nowarn', patch],
                       cwd=tree, capture_output=True)
    if r.returncode:
        body = subprocess.run(
            ['sed', '/^--- a\\//,$!d', patch], capture_output=True, check=True,
        ).stdout
        p = subprocess.run(
            ['patch', '-p1', '--forward', '--batch',
             '--no-backup-if-mismatch'],
            cwd=tree, input=body, capture_output=True)
        if p.returncode:
            fails = 1
            out = (p.stderr or p.stdout).decode(errors='replace').splitlines()
            first = out[0] if out else 'patch failed'
            print('  FAIL %s: %s' % (name, first[:110]))
            return 1
    mod = module_dir(patch)
    if os.path.isdir(mod):
        shutil.copytree(mod, tree, dirs_exist_ok=True)
    return 0


def run_wrapper(tree, patch):
    key = header_field(patch, 'VMM_SOURCE')
    env = dict(os.environ,
               VMM_SOURCE_DIR=source_dir(key) if key else '',
               VMM_SRC=tree,
               VMM_BUILD=os.path.join(ROOT, 'build'),
               VMM_ENGINE='qemu',
               VMM_FLAG=header_field(patch, 'VMM_FLAG'))
    r = subprocess.run(['bash', patch, tree], env=env)
    return 0 if r.returncode == 0 else 1


def compare(a, b):
    cmd = ['diff', '-rq']
    for name in IGNORED:
        cmd += ['--exclude=' + name]
    r = subprocess.run(cmd + [a, b], capture_output=True, text=True)
    out = [l for l in r.stdout.splitlines()
           if 'subprojects' not in l]
    for line in out:
        print('  DIFF', line)
    return len(out)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('tarball')
    ap.add_argument('--compare')
    ap.add_argument('--work')
    ap.add_argument('--keep', action='store_true')
    args = ap.parse_args()

    work = args.work or tempfile.mkdtemp(prefix='vmm-replay-',
                                        dir='/tmp/opencode'
                                        if os.path.isdir('/tmp/opencode') else None)
    os.makedirs(work, exist_ok=True)
    if os.path.isdir(args.tarball):
        tree = os.path.join(work, 'qemu-base')
        shutil.rmtree(tree, ignore_errors=True)
        shutil.copytree(args.tarball, tree, symlinks=True,
                        ignore=shutil.ignore_patterns('.git'))
    else:
        subprocess.run(['tar', '-xf', args.tarball, '-C', work], check=True)
        tops = [d for d in os.listdir(work) if d.startswith('qemu-')]
        if len(tops) != 1:
            sys.exit('expected exactly one qemu-* directory in %s, got %r'
                     % (work, tops))
        tree = os.path.join(work, tops[0])

    failed = 0
    for patch in sorted(glob.glob(PATCH_DIR + '/*')):
        name = os.path.basename(patch)
        if patch.endswith('.sh'):
            n = run_wrapper(tree, patch)
            print(name, 'ok' if not n else 'failed')
            failed += n
        elif patch.endswith('.patch'):
            n = apply_patch(tree, patch)
            print(name, 'fail', n)
            failed += n
    print('TOTAL FAILED SECTIONS:', failed)

    compared = 0
    if args.compare:
        compared = compare(tree, args.compare)
        print('TOTAL DIFFERING FILES:', compared)

    if not args.keep and not args.work:
        shutil.rmtree(work, ignore_errors=True)
    return 1 if failed or compared else 0


if __name__ == '__main__':
    sys.exit(main())
