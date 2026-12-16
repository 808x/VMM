#!/usr/bin/env python3
"""Replay the QEMU patch stack onto a pristine tree and report conflicts.

Usage:
    tests/verify-patches.py TARBALL [--compare DIR] [--work DIR] [--keep]

Applies patches/qemu/* in filename order (the .sh overlay runs in place),
installs each patch's module tree (VMM_MODULES header, or the default
<patchedir>/modules/<stem>), and prints a per-patch failure count.
--compare diffs the result against a reference tree (for the locked
upstream, where the replay should reproduce the build tree exactly).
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
OVERLAY = os.path.join(PATCH_DIR, '0002-vmvga.sh')
OVERLAY_SRC = os.path.join(ROOT, 'src', 'vmvga')
if not os.path.isdir(OVERLAY_SRC):
    OVERLAY_SRC = os.path.join(ROOT, 'archive', 'src', 'vmvga')

IGNORED = ('__pycache__', '.git', '.vmm-patched', 'scratch')


def read(path):
    return open(path, encoding='utf-8', errors='replace').read()


def module_dir(patch):
    text = read(patch)
    m = re.search(r'(?m)^# VMM_MODULES:\s*(\S+)', text)
    if m:
        return os.path.join(ROOT, m.group(1))
    stem = os.path.basename(patch)[:-6]
    return os.path.join(os.path.dirname(patch), 'modules', stem)


def apply_patch(tree, patch):
    fails = 0
    for section in re.split(r'(?m)^(?=diff --git )', read(patch)):
        if '@@' not in section:
            continue
        r = subprocess.run(['git', 'apply', '--whitespace=nowarn', '-'],
                           cwd=tree, input=section.encode(),
                           capture_output=True)
        if r.returncode:
            fails += 1
            first = (r.stderr.decode(errors='replace').splitlines() or [''])[0]
            print('  FAIL %s: %s' % (os.path.basename(patch), first[:110]))
    mod = module_dir(patch)
    if os.path.isdir(mod):
        shutil.copytree(mod, tree, dirs_exist_ok=True)
    return fails


def run_overlay(tree):
    env = dict(os.environ,
               VMM_SOURCE_DIR=OVERLAY_SRC,
               VMM_SRC=tree,
               VMM_BUILD=os.path.join(ROOT, 'build'),
               VMM_ENGINE='qemu')
    r = subprocess.run(['bash', OVERLAY, tree], env=env)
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
        if patch.endswith('.sh'):
            failed += run_overlay(tree)
            print(os.path.basename(patch), 'overlay')
        elif patch.endswith('.patch'):
            n = apply_patch(tree, patch)
            print(os.path.basename(patch), 'fail', n)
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
