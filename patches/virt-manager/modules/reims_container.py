# Copyright 2026
#
# This work is licensed under the GNU GPLv2 or later.
"""Own the reims-vgpu embed container inside virt-manager.

The container is an X11 window published as _REIMS_EMBED_PARENT on the root.
reims-vgpu reads REIMS_VGPU_WINDOW_PARENT=@_REIMS_EMBED_PARENT and wraps
that XID with SDL_PROP_WINDOW_CREATE_X11_WINDOW_NUMBER at creation. Keeping
the X connection and window here means no helper process can die and leave
a stale XID.

Starting through virt-manager creates the container; starting through virsh
does not, giving the normal standalone Reims window.
"""

import ctypes
import ctypes.util

from virtinst import log

_PROP = "_REIMS_EMBED_PARENT"
_P = ctypes.c_void_p
_U = ctypes.c_ulong
_I = ctypes.c_int

X = ctypes.CDLL(ctypes.util.find_library("X11"))
X.XOpenDisplay.argtypes = [ctypes.c_char_p]
X.XOpenDisplay.restype = _P
X.XDefaultRootWindow.argtypes = [_P]
X.XDefaultRootWindow.restype = _U
X.XCreateSimpleWindow.argtypes = [_P, _U, _I, _I, _U, _U, _U, _U, _U]
X.XCreateSimpleWindow.restype = _U
X.XMapWindow.argtypes = [_P, _U]
X.XMoveWindow.argtypes = [_P, _U, _I, _I]
X.XDestroyWindow.argtypes = [_P, _U]
X.XInternAtom.argtypes = [_P, ctypes.c_char_p, _I]
X.XInternAtom.restype = _U
X.XChangeProperty.argtypes = [_P, _U, _U, _U, _I, _I, _P, _I]
X.XDeleteProperty.argtypes = [_P, _U, _U]
X.XGetWindowAttributes.argtypes = [_P, _U, _P]
X.XGetWindowAttributes.restype = _I
X.XGetWindowProperty.argtypes = [
    _P, _U, _U, ctypes.c_long, ctypes.c_long, _I, _U, ctypes.POINTER(_U),
    ctypes.POINTER(_I), ctypes.POINTER(_U), ctypes.POINTER(_U), ctypes.POINTER(_P)]
X.XGetWindowProperty.restype = _I
X.XFree.argtypes = [_P]
X.XFlush.argtypes = [_P]
X.XQueryTree.argtypes = [_P, _U, ctypes.POINTER(_U), ctypes.POINTER(_U),
                        ctypes.POINTER(ctypes.POINTER(_U)), ctypes.POINTER(ctypes.c_uint)]
X.XQueryTree.restype = _I
X.XSetTransientForHint.argtypes = [_P, _U, _U]
X.XMoveWindow.argtypes = [_P, _U, _I, _I]
X.XResizeWindow.argtypes = [_P, _U, ctypes.c_uint, ctypes.c_uint]
X.XGetGeometry.argtypes = [_P, _U, ctypes.POINTER(_U), ctypes.POINTER(_I),
                           ctypes.POINTER(_I), ctypes.POINTER(ctypes.c_uint),
                           ctypes.POINTER(ctypes.c_uint), ctypes.POINTER(ctypes.c_uint),
                           ctypes.POINTER(ctypes.c_uint)]
X.XGetGeometry.restype = _I

_SKIP_TASKBAR = "_NET_WM_STATE_SKIP_TASKBAR"
_SKIP_PAGER = "_NET_WM_STATE_SKIP_PAGER"
_WINDOW_TYPE = "_NET_WM_WINDOW_TYPE"
_TYPE_UTILITY = "_NET_WM_WINDOW_TYPE_UTILITY"
_STATE = "_NET_WM_STATE"

_dpy = None
_root = None
_win = 0


def _valid(xid):
    if not xid:
        return False
    scratch = (ctypes.c_ubyte * 256)()
    return X.XGetWindowAttributes(_dpy, xid, scratch) != 0


def _publish(win):
    atom = X.XInternAtom(_dpy, _PROP.encode(), False)
    xa_window = X.XInternAtom(_dpy, b"WINDOW", False) or 20
    value = _U(win)
    X.XChangeProperty(_dpy, _root, atom, xa_window, 32, 0,
                      ctypes.byref(value), 1)
    X.XFlush(_dpy)


def xid():
    """Current container XID from the root property, or 0.

    The Console View publishes a GTK-child XID here when it opens. That
    takes precedence; we only fall back to our own root child when no
    viewer is present (startup from Details/virsh).
    """
    global _dpy, _root, _win
    if _dpy is None:
        _dpy = X.XOpenDisplay(None)
        if not _dpy:
            return 0
        _root = X.XDefaultRootWindow(_dpy)
    atom = X.XInternAtom(_dpy, _PROP.encode(), True)
    if atom:
        typ = ctypes.c_ulong()
        fmt = ctypes.c_int()
        n = ctypes.c_ulong()
        after = ctypes.c_ulong()
        data = ctypes.c_void_p()
        rc = X.XGetWindowProperty(_dpy, _root, atom, 0, 1, 0, 0,
                                  ctypes.byref(typ), ctypes.byref(fmt),
                                  ctypes.byref(n), ctypes.byref(after),
                                  ctypes.byref(data))
        published = 0
        if rc == 0 and data.value and n.value > 0:
            published = ctypes.c_ulong.from_address(data.value).value
        if data.value:
            X.XFree(data)
        if published and _valid(published):
            return published
    return _win if _valid(_win) else 0


def is_reims_vm(vm):
    try:
        args = [a.value for a in vm.get_xmlobj().xmlns_qemu.args]
    except Exception:
        return False
    return any("reims-graphics-pci" in a for a in args)


def inject_env(vm):
    """Add REIMS_VGPU_WINDOW_PARENT to the persistent domain XML."""
    try:
        import libvirt
        backend = vm.get_backend()
        xml = backend.XMLDesc(libvirt.VIR_DOMAIN_XML_INACTIVE)
        if "REIMS_VGPU_WINDOW_PARENT" in xml:
            return
        xml = xml.replace("  </qemu:commandline>",
            "    <qemu:env name='REIMS_VGPU_WINDOW_PARENT' "
            "value='@_REIMS_EMBED_PARENT'/>\n  </qemu:commandline>")
        vm.conn.get_backend().defineXML(xml)
    except Exception as e:  # pragma: no cover
        log.debug("reims container: cannot inject env: %s", e)


def ensure_container(vm):
    """Create the container before the VM starts. Called from startup()."""
    global _win, _dpy, _root
    if not is_reims_vm(vm):
        return
    inject_env(vm)
    if xid():
        return
    if _dpy is None:
        _dpy = X.XOpenDisplay(None)
        if not _dpy:
            return
        _root = X.XDefaultRootWindow(_dpy)
    if _win and not _valid(_win):
        _win = 0
    published = xid()
    if published:
        # The Console View created the child inside the graphics widget
        # before start. Adopt it; never create our own.
        log.debug("reims container: adopting 0x%x" % published)
        return
    console = _console_parent(vm.get_name())
    if not _win:
        # Child of the GTK client window, so SDL builds XI2 state inside
        # GTK's hierarchy from creation — no post-map reparent.
        _win = X.XCreateSimpleWindow(_dpy, console, 0, 0, 1920, 1080, 0, 0, 0)
        X.XMapWindow(_dpy, _win)
        X.XFlush(_dpy)
    _publish(_win)
    log.debug("reims container: 0x%x" % _win)


def _set_atom(win, name, value):
    atom = X.XInternAtom(_dpy, name.encode(), False)
    val = X.XInternAtom(_dpy, value.encode(), False)
    data = (ctypes.c_ulong * 1)(val)
    X.XChangeProperty(_dpy, win, atom,
                      X.XInternAtom(_dpy, b"ATOM", False) or 4,
                      32, 0, ctypes.cast(data, _P), 1)


def _set_wm_hints(win, console):
    X.XSetTransientForHint(_dpy, win, console)
    _set_atom(win, _WINDOW_TYPE, _TYPE_UTILITY)
    state = X.XInternAtom(_dpy, _STATE.encode(), False)
    skip1 = X.XInternAtom(_dpy, _SKIP_TASKBAR.encode(), False)
    skip2 = X.XInternAtom(_dpy, _SKIP_PAGER.encode(), False)
    data = (ctypes.c_ulong * 2)(skip1, skip2)
    X.XChangeProperty(_dpy, win, state,
                      X.XInternAtom(_dpy, b"ATOM", False) or 4,
                      32, 0, ctypes.cast(data, _P), 2)
    X.XFlush(_dpy)


def _place_over_console(win, console):
    """Position the container over the console's client area."""
    root = ctypes.c_ulong()
    parent = ctypes.c_ulong()
    gx, gy = ctypes.c_int(), ctypes.c_int()
    w, h = ctypes.c_uint(), ctypes.c_uint()
    bw, depth = ctypes.c_uint(), ctypes.c_uint()
    if X.XGetGeometry(_dpy, console, ctypes.byref(root), ctypes.byref(gx),
                      ctypes.byref(gy), ctypes.byref(w), ctypes.byref(h),
                      ctypes.byref(bw), ctypes.byref(depth)):
        X.XMoveWindow(_dpy, win, gx.value, gy.value)
        X.XResizeWindow(_dpy, win, w.value, h.value)
        X.XFlush(_dpy)


def _console_parent(vmname):
    """Find the virt-manager console client XID for this VM."""
    name_atom = X.XInternAtom(_dpy, b"WM_NAME", False)
    cls_atom = X.XInternAtom(_dpy, b"WM_CLASS", False)
    want = ("%s on QEMU/KVM" % vmname).encode()

    def children(win):
        r = ctypes.c_ulong()
        p = ctypes.c_ulong()
        kids = ctypes.POINTER(ctypes.c_ulong)()
        n = ctypes.c_uint()
        if X.XQueryTree(_dpy, win, ctypes.byref(r), ctypes.byref(p),
                        ctypes.byref(kids), ctypes.byref(n)) == 0:
            return []
        try:
            return [kids[i] for i in range(n.value)]
        finally:
            X.XFree(kids)

    def prop(win, atom):
        typ = ctypes.c_ulong()
        fmt = ctypes.c_int()
        n = ctypes.c_ulong()
        after = ctypes.c_ulong()
        data = ctypes.c_void_p()
        rc = X.XGetWindowProperty(_dpy, win, atom, 0, 128, 0, 0,
                                  ctypes.byref(typ), ctypes.byref(fmt),
                                  ctypes.byref(n), ctypes.byref(after),
                                  ctypes.byref(data))
        if rc != 0 or not data.value:
            return b""
        try:
            return ctypes.string_at(data, n.value)
        finally:
            X.XFree(data)

    def walk(win):
        cls = prop(win, cls_atom)
        if b"virt-manager" in cls and want in prop(win, name_atom):
            return win
        for kid in children(win):
            found = walk(kid)
            if found:
                return found
        return 0

    found = walk(_root)
    return found if found else _root
