#!/usr/bin/env python3
"""Reparent reims-vgpu's SDL window into a virt-manager console viewport.

Finds the X11 toplevel whose WM_CLASS is 'reims-vgpu' (optionally owned by
a given PID), reparents it into TARGET, releases the LD_PRELOAD map shim
with _VIRTMGR_GTK_UNLOCK, and mirrors target resizes to the child.  On exit
the window is handed back to root so QEMU never sees its parent destroyed.

Usage:
  reims-embed.py TARGET_XID [--pid PID]

TARGET_XID may be decimal or 0x-prefixed hex.  Also accepts
VIRTMGR_REIMS_TARGET from the environment.
"""

import argparse
import ctypes
import ctypes.util
import os
import signal
import sys
import time

Xlib = ctypes.CDLL(ctypes.util.find_library("X11"))

_ULONG = ctypes.c_ulong
_INT = ctypes.c_int
_PTR = ctypes.c_void_p

Xlib.XOpenDisplay.argtypes = [ctypes.c_char_p]
Xlib.XOpenDisplay.restype = _PTR
Xlib.XCloseDisplay.argtypes = [_PTR]
Xlib.XDefaultRootWindow.argtypes = [_PTR]
Xlib.XDefaultRootWindow.restype = _ULONG
Xlib.XInternAtom.argtypes = [_PTR, ctypes.c_char_p, _INT]
Xlib.XInternAtom.restype = _ULONG
Xlib.XChangeProperty.argtypes = [_PTR, _ULONG, _ULONG, _ULONG, _INT, _INT,
                                 _PTR, _INT]
Xlib.XDeleteProperty.argtypes = [_PTR, _ULONG, _ULONG]
Xlib.XQueryTree.argtypes = [_PTR, _ULONG, ctypes.POINTER(_ULONG),
                            ctypes.POINTER(_ULONG),
                            ctypes.POINTER(ctypes.POINTER(_ULONG)),
                            ctypes.POINTER(ctypes.c_uint)]
Xlib.XQueryTree.restype = _INT
Xlib.XGetWindowProperty.argtypes = [_PTR, _ULONG, _ULONG, ctypes.c_long,
                                    ctypes.c_long, _INT, _ULONG,
                                    ctypes.POINTER(_ULONG),
                                    ctypes.POINTER(_INT),
                                    ctypes.POINTER(_ULONG),
                                    ctypes.POINTER(_ULONG),
                                    ctypes.POINTER(_PTR)]
Xlib.XGetWindowProperty.restype = _INT
Xlib.XFree.argtypes = [_PTR]
Xlib.XReparentWindow.argtypes = [_PTR, _ULONG, _ULONG, _INT, _INT]
Xlib.XReparentWindow.restype = _INT
Xlib.XUnmapWindow.argtypes = [_PTR, _ULONG]
Xlib.XMapWindow.argtypes = [_PTR, _ULONG]
Xlib.XResizeWindow.argtypes = [_PTR, _ULONG, _INT, _INT]
Xlib.XSetInputFocus.argtypes = [_PTR, _ULONG, _INT, ctypes.c_long]
Xlib.XGetGeometry.argtypes = [_PTR, _ULONG, ctypes.POINTER(_ULONG),
                              ctypes.POINTER(_INT), ctypes.POINTER(_INT),
                              ctypes.POINTER(ctypes.c_uint),
                              ctypes.POINTER(ctypes.c_uint),
                              ctypes.POINTER(ctypes.c_uint),
                              ctypes.POINTER(ctypes.c_uint)]
Xlib.XGetGeometry.restype = _INT
Xlib.XChangeSaveSet.argtypes = [_PTR, _ULONG, _INT]
Xlib.XFlush.argtypes = [_PTR]
Xlib.XSync.argtypes = [_PTR, _INT]

# X11 RevertToParent = 2; Insert = 0, Delete = 1.
_REVERT_PARENT = 2
_SAVE_INSERT = 0
_SAVE_DELETE = 1
_UNLOCK_ATOM = b"_VIRTMGR_GTK_UNLOCK"

_ERRTYPE = ctypes.CFUNCTYPE(_INT, _PTR, _PTR)


@_ERRTYPE
def _quiet_error(_dpy, _ev):
    return 0


Xlib.XSetErrorHandler.argtypes = [_PTR]
Xlib.XSetErrorHandler.restype = _PTR
_old_handler = None


def _guard(enable):
    global _old_handler
    if enable:
        _old_handler = Xlib.XSetErrorHandler(
            ctypes.cast(_quiet_error, _PTR))
    elif _old_handler:
        Xlib.XSetErrorHandler(_old_handler)
        _old_handler = None


def _prop(dpy, win, name):
    atom = Xlib.XInternAtom(dpy, name, True)
    if not atom:
        return None
    rtype, rfmt, n, after = _ULONG(), _INT(), _ULONG(), _ULONG()
    data = _PTR()
    rc = Xlib.XGetWindowProperty(dpy, win, atom, 0, 128, 0, 0,
                                 ctypes.byref(rtype), ctypes.byref(rfmt),
                                 ctypes.byref(n), ctypes.byref(after),
                                 ctypes.byref(data))
    if rc != 0 or not data.value:
        return None
    try:
        width = ctypes.sizeof(ctypes.c_long) if rfmt.value == 32 else 1
        return ctypes.string_at(data, n.value * width)
    finally:
        Xlib.XFree(data)


def _children(dpy, win):
    root, parent = _ULONG(), _ULONG()
    kids = ctypes.POINTER(_ULONG)()
    nkids = ctypes.c_uint()
    if not Xlib.XQueryTree(dpy, win, ctypes.byref(root), ctypes.byref(parent),
                           ctypes.byref(kids), ctypes.byref(nkids)):
        return []
    try:
        return [kids[i] for i in range(nkids.value)]
    finally:
        Xlib.XFree(kids)


def _alive(dpy, win):
    root, x, y = _ULONG(), _INT(), _INT()
    w, h, bw, depth = (ctypes.c_uint() for _ in range(4))
    return bool(Xlib.XGetGeometry(dpy, win, ctypes.byref(root),
                                  ctypes.byref(x), ctypes.byref(y),
                                  ctypes.byref(w), ctypes.byref(h),
                                  ctypes.byref(bw), ctypes.byref(depth)))


def _size(dpy, win):
    root, x, y = _ULONG(), _INT(), _INT()
    w, h, bw, depth = (ctypes.c_uint() for _ in range(4))
    if not Xlib.XGetGeometry(dpy, win, ctypes.byref(root),
                             ctypes.byref(x), ctypes.byref(y),
                             ctypes.byref(w), ctypes.byref(h),
                             ctypes.byref(bw), ctypes.byref(depth)):
        return None
    return w.value, h.value


def _find_reims_window(dpy, pid):
    root = Xlib.XDefaultRootWindow(dpy)
    candidates = []
    for top in _children(dpy, root):
        candidates.append(top)
        candidates.extend(_children(dpy, top))
    for win in candidates:
        cls = _prop(dpy, win, b"WM_CLASS")
        if not cls or b"reims-vgpu" not in cls:
            continue
        if pid is not None:
            raw = _prop(dpy, win, b"_NET_WM_PID")
            if not raw or len(raw) < ctypes.sizeof(ctypes.c_long):
                continue
            wpid = ctypes.c_ulong.from_buffer_copy(raw).value & 0xFFFFFFFF
            if wpid != pid:
                continue
        return win
    return None


def _set_unlock(dpy, win):
    atom = Xlib.XInternAtom(dpy, _UNLOCK_ATOM, False)
    xa_window = Xlib.XInternAtom(dpy, b"WINDOW", False) or 20
    root = Xlib.XDefaultRootWindow(dpy)
    value = _ULONG(win)
    Xlib.XChangeProperty(dpy, root, atom, xa_window, 32, 0,
                         ctypes.byref(value), 1)
    Xlib.XFlush(dpy)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("target", nargs="?",
                    default=os.environ.get("VIRTMGR_REIMS_TARGET"))
    ap.add_argument("--pid", type=int, default=None)
    ap.add_argument("--timeout", type=float, default=30.0)
    args = ap.parse_args()
    if not args.target:
        ap.error("TARGET_XID is required (or set VIRTMGR_REIMS_TARGET)")
    target = int(args.target, 0)

    dpy = Xlib.XOpenDisplay(None)
    if not dpy:
        print("reims-embed: cannot open display", file=sys.stderr)
        return 1

    deadline = time.time() + args.timeout
    child = None
    while time.time() < deadline:
        _guard(True)
        child = _find_reims_window(dpy, args.pid)
        _guard(False)
        if child:
            break
        time.sleep(0.25)
    if not child:
        print("reims-embed: no reims-vgpu window found", file=sys.stderr)
        Xlib.XCloseDisplay(dpy)
        return 1

    embedded = False

    def restore(*_a):
        nonlocal embedded
        if not embedded:
            return
        _guard(True)
        if _alive(dpy, child):
            Xlib.XChangeSaveSet(dpy, child, _SAVE_DELETE)
            Xlib.XUnmapWindow(dpy, child)
            Xlib.XReparentWindow(dpy, child,
                                 Xlib.XDefaultRootWindow(dpy), 0, 0)
            _set_unlock(dpy, child)
            Xlib.XMapWindow(dpy, child)
            Xlib.XFlush(dpy)
        _guard(False)
        embedded = False
        raise SystemExit(0)

    signal.signal(signal.SIGINT, restore)
    signal.signal(signal.SIGTERM, restore)

    _guard(True)
    Xlib.XUnmapWindow(dpy, child)
    ok = Xlib.XReparentWindow(dpy, child, target, 0, 0)
    Xlib.XFlush(dpy)
    if ok:
        embedded = True
        Xlib.XChangeSaveSet(dpy, child, _SAVE_INSERT)
        _set_unlock(dpy, child)
        sz = _size(dpy, target)
        if sz and sz[0] > 1 and sz[1] > 1:
            Xlib.XResizeWindow(dpy, child, sz[0], sz[1])
        Xlib.XMapWindow(dpy, child)
        Xlib.XSetInputFocus(dpy, child, _REVERT_PARENT, 0)
        Xlib.XFlush(dpy)
        Xlib.XSync(dpy, False)
    _guard(False)
    if not ok:
        print("reims-embed: reparent failed", file=sys.stderr)
        Xlib.XCloseDisplay(dpy)
        return 1
    print("reims-embed: embedded window 0x%x into 0x%x" % (child, target))

    last = None
    while True:
        _guard(True)
        if not _alive(dpy, child) or not _alive(dpy, target):
            _guard(False)
            break
        sz = _size(dpy, target)
        if sz and sz != last and sz[0] > 1 and sz[1] > 1:
            Xlib.XResizeWindow(dpy, child, sz[0], sz[1])
            Xlib.XFlush(dpy)
            last = sz
        _guard(False)
        time.sleep(0.2)
    return 0


if __name__ == "__main__":
    sys.exit(main())
