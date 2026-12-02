#!/usr/bin/env python3
"""Create the plain X window reims-vgpu embeds into.

reims-vgpu reads REIMS_VGPU_WINDOW_PARENT=@_REIMS_EMBED_PARENT and
reparents its SDL window into the XID held by this root property, before
it maps the window. virt-manager's console then reparents this plain
container (not the SDL window) into the console viewport, so SDL never
sees a reparent and keeps its grab, focus and input state intact.

Run once per X session, before starting the VM.
"""

import ctypes
import ctypes.util
import time

X = ctypes.CDLL(ctypes.util.find_library("X11"))
P = ctypes.c_void_p
U = ctypes.c_ulong
I = ctypes.c_int

X.XOpenDisplay.argtypes = [ctypes.c_char_p]
X.XOpenDisplay.restype = P
X.XDefaultRootWindow.argtypes = [P]
X.XDefaultRootWindow.restype = U
X.XCreateSimpleWindow.argtypes = [P, U, I, I, U, U, U, U, U]
X.XCreateSimpleWindow.restype = U
X.XMapWindow.argtypes = [P, U]
X.XMoveWindow.argtypes = [P, U, I, I]
X.XInternAtom.argtypes = [P, ctypes.c_char_p, I]
X.XInternAtom.restype = U
X.XChangeProperty.argtypes = [P, U, U, U, I, I, P, I]
X.XFlush.argtypes = [P]

dpy = X.XOpenDisplay(None)
if not dpy:
    raise SystemExit("cannot open display")
root = X.XDefaultRootWindow(dpy)
win = X.XCreateSimpleWindow(dpy, root, 0, 0, 1920, 1080, 0, 0, 0)
# Keep off-screen so it never flashes as a standalone window. SDL wraps
# this XID; the console reparents and shows it in the right place.
X.XMoveWindow(dpy, win, -3000, -3000)
X.XMapWindow(dpy, win)
atom = X.XInternAtom(dpy, b"_REIMS_EMBED_PARENT", False)
xa_window = X.XInternAtom(dpy, b"WINDOW", False) or 20
value = U(win)
X.XChangeProperty(dpy, root, atom, xa_window, 32, 0,
                  ctypes.byref(value), 1)
X.XFlush(dpy)
print("reims embed target: 0x%x" % win, flush=True)
while True:
    X.XFlush(dpy)
    time.sleep(60)
