# Copyright 2026
#
# This work is licensed under the GNU GPLv2 or later.
# See the COPYING file in the top-level directory.
"""Embed QEMU's GTK window into the virt-manager console.

The VM runs QEMU with `-display gtk` and a libvirt SPICE graphics
device.  SPICE still carries the agent, clipboard and USB channels; the
video is QEMU's own X11 toplevel, reparented into the console viewport.
"""

import ctypes
import ctypes.util
import os
import re
import select
import threading
import time

import libvirt
import gi

gi.require_version("Gdk", "3.0")
gi.require_version("Gtk", "3.0")
from gi.repository import Gdk
from gi.repository import GLib
from gi.repository import GObject
from gi.repository import Gtk

try:
    gi.require_version("GdkX11", "3.0")
    from gi.repository import GdkX11
    GI_GDKX11_IMPORT_ERROR = None
except (ValueError, ImportError) as _e:
    GdkX11 = None
    GI_GDKX11_IMPORT_ERROR = str(_e)

from virtinst import log

from . import viewers as _vw
from .viewers import SpiceViewer


_EVENT_MASK = (1 << 17) | (1 << 15) | (1 << 16) | (1 << 9) | (1 << 2)
_SETMODE_INSERT = 0
_SETMODE_DELETE = 1
_UNLOCK_ATOM = b"_VIRTMGR_GTK_UNLOCK"

# Linux KEY_* codes for virDomainSendKey; the Send Key menu combos only.
_GDK_KEYVAL_NAME_TO_LINUX_KEYCODE = {
    "Control_L": 29, "Control_R": 97,
    "Shift_L": 42, "Shift_R": 54,
    "Alt_L": 56, "Alt_R": 100,
    "Meta_L": 125, "Meta_R": 126,
    "Super_L": 125, "Super_R": 126,
    "BackSpace": 14,
    "Delete": 111,
    "Escape": 1,
    "Print": 99,
}
for _i in range(1, 11):
    _GDK_KEYVAL_NAME_TO_LINUX_KEYCODE["F%d" % _i] = 58 + _i
_GDK_KEYVAL_NAME_TO_LINUX_KEYCODE["F11"] = 87
_GDK_KEYVAL_NAME_TO_LINUX_KEYCODE["F12"] = 88


# Module scope: a dynamically created Structure subclass corrupts
# weakref dealloc on CPython 3.13.
class _XWindowAttributes(ctypes.Structure):
    _fields_ = [
        ("x", ctypes.c_int),
        ("y", ctypes.c_int),
        ("width", ctypes.c_int),
        ("height", ctypes.c_int),
        ("border_width", ctypes.c_int),
        ("depth", ctypes.c_int),
        ("visual", ctypes.c_void_p),
        ("root", ctypes.c_ulong),
        ("class", ctypes.c_int),
        ("bit_gravity", ctypes.c_int),
        ("win_gravity", ctypes.c_int),
        ("backing_store", ctypes.c_int),
        ("backing_planes", ctypes.c_ulong),
        ("backing_pixel", ctypes.c_ulong),
        ("save_under", ctypes.c_int),
        ("colormap", ctypes.c_ulong),
        ("map_state", ctypes.c_int),
        ("all_event_masks", ctypes.c_ulong),
        ("your_event_mask", ctypes.c_ulong),
        ("do_not_propagate_mask", ctypes.c_ulong),
        ("override_redirect", ctypes.c_int),
    ]


_xget_attrs_instance = _XWindowAttributes()


# XEvent fields used by the create watcher.  XNextEvent writes a 192-byte
# XEvent on LP64; the buffer is deliberately oversized.
_ANY_EVENT = 0
_BUTTON_PRESS = 4
_CREATE_NOTIFY = 16
_DESTROY_NOTIFY = 17
_CONFIGURE_NOTIFY = 22
_PROPERTY_NOTIFY = 28
_SUBSTRUCTURE_NOTIFY_MASK = 1 << 19
_PROPERTY_CHANGE_MASK = 1 << 22
_STRUCTURE_NOTIFY_MASK = 1 << 17


class _XAnyEvent(ctypes.Structure):
    _fields_ = [
        ("type", ctypes.c_int),
        ("serial", ctypes.c_ulong),
        ("send_event", ctypes.c_int),
        ("display", ctypes.c_void_p),
        ("window", ctypes.c_ulong),
    ]


class _XCreateWindowEvent(ctypes.Structure):
    _fields_ = [
        ("type", ctypes.c_int),
        ("serial", ctypes.c_ulong),
        ("send_event", ctypes.c_int),
        ("display", ctypes.c_void_p),
        ("parent", ctypes.c_ulong),
        ("window", ctypes.c_ulong),
        ("x", ctypes.c_int),
        ("y", ctypes.c_int),
        ("width", ctypes.c_int),
        ("height", ctypes.c_int),
        ("border_width", ctypes.c_int),
        ("override_redirect", ctypes.c_int),
    ]


class _XConfigureEvent(ctypes.Structure):
    _fields_ = [
        ("type", ctypes.c_int),
        ("serial", ctypes.c_ulong),
        ("send_event", ctypes.c_int),
        ("display", ctypes.c_void_p),
        ("event", ctypes.c_ulong),
        ("window", ctypes.c_ulong),
        ("x", ctypes.c_int),
        ("y", ctypes.c_int),
        ("width", ctypes.c_int),
        ("height", ctypes.c_int),
        ("border_width", ctypes.c_int),
        ("above", ctypes.c_ulong),
        ("override_redirect", ctypes.c_int),
    ]


class _XPropertyEvent(ctypes.Structure):
    _fields_ = [
        ("type", ctypes.c_int),
        ("serial", ctypes.c_ulong),
        ("send_event", ctypes.c_int),
        ("display", ctypes.c_void_p),
        ("window", ctypes.c_ulong),
        ("atom", ctypes.c_ulong),
        ("time", ctypes.c_ulong),
        ("state", ctypes.c_int),
    ]


class _XDestroyWindowEvent(ctypes.Structure):
    _fields_ = [
        ("type", ctypes.c_int),
        ("serial", ctypes.c_ulong),
        ("send_event", ctypes.c_int),
        ("display", ctypes.c_void_p),
        ("event", ctypes.c_ulong),
        ("window", ctypes.c_ulong),
    ]


class _XerrGuard:
    """Install a silent X error handler for the duration of a call.

    Raw Xlib calls are not covered by GDK's traps; an async BadWindow on a
    closing QEMU window reaches the default handler, which exits the
    process.  Callers must XSync before leaving.
    """

    def __init__(self):
        self._old = None

    def __enter__(self):
        lib = get_xlib()
        handler = ctypes.cast(lib._silent_handler, ctypes.c_void_p)
        self._old = lib.XSetErrorHandler(handler)
        return self

    def __exit__(self, *exc):
        if self._old:
            get_xlib().XSetErrorHandler(self._old)
            self._old = None
        return False


def get_xlib():
    lib = getattr(get_xlib, "_lib", None)
    if lib is not None:
        return lib
    lib = ctypes.CDLL(ctypes.util.find_library("X11"))
    libtype = ctypes.CFUNCTYPE(ctypes.c_int, ctypes.c_void_p, ctypes.c_void_p)

    @libtype
    def _silent_xerror_handler(_display, _ev):
        # Xlib requires 0 for handled errors.
        return 0

    lib._XerrPT = libtype
    lib._silent_handler = _silent_xerror_handler
    lib.XSetErrorHandler.argtypes = [ctypes.c_void_p]
    lib.XSetErrorHandler.restype = ctypes.c_void_p
    get_xlib._lib = lib
    return lib


def xerr_guard():
    return _XerrGuard()


def _xlib():
    lib = get_xlib()
    if getattr(lib, "_embed_ready", False):
        return lib

    lib.XInitThreads.argtypes = []
    lib.XInitThreads.restype = ctypes.c_int
    lib.XInitThreads()
    lib.XOpenDisplay.argtypes = [ctypes.c_char_p]
    lib.XOpenDisplay.restype = ctypes.c_void_p
    lib.XCloseDisplay.argtypes = [ctypes.c_void_p]
    lib.XDefaultRootWindow.argtypes = [ctypes.c_void_p]
    lib.XDefaultRootWindow.restype = ctypes.c_ulong
    lib.XReparentWindow.argtypes = [ctypes.c_void_p, ctypes.c_ulong,
                                    ctypes.c_ulong, ctypes.c_int,
                                    ctypes.c_int]
    lib.XReparentWindow.restype = ctypes.c_int
    lib.XFlush.argtypes = [ctypes.c_void_p]
    lib.XUnmapWindow.argtypes = [ctypes.c_void_p, ctypes.c_ulong]
    lib.XMapWindow.argtypes = [ctypes.c_void_p, ctypes.c_ulong]
    lib.XResizeWindow.argtypes = [ctypes.c_void_p, ctypes.c_ulong,
                                  ctypes.c_int, ctypes.c_int]
    lib.XSetInputFocus.argtypes = [ctypes.c_void_p, ctypes.c_ulong,
                                   ctypes.c_int, ctypes.c_long]
    lib.XSync.argtypes = [ctypes.c_void_p, ctypes.c_int]
    lib.XInternAtom.argtypes = [ctypes.c_void_p, ctypes.c_char_p,
                                ctypes.c_int]
    lib.XInternAtom.restype = ctypes.c_ulong
    lib.XChangeProperty.argtypes = [ctypes.c_void_p, ctypes.c_ulong,
                                    ctypes.c_ulong, ctypes.c_ulong,
                                    ctypes.c_int, ctypes.c_int,
                                    ctypes.c_void_p, ctypes.c_int]
    lib.XDeleteProperty.argtypes = [ctypes.c_void_p, ctypes.c_ulong,
                                    ctypes.c_ulong]
    lib.XGetGeometry.argtypes = [ctypes.c_void_p, ctypes.c_ulong,
                                 ctypes.POINTER(ctypes.c_ulong),
                                 ctypes.POINTER(ctypes.c_int),
                                 ctypes.POINTER(ctypes.c_int),
                                 ctypes.POINTER(ctypes.c_uint),
                                 ctypes.POINTER(ctypes.c_uint),
                                 ctypes.POINTER(ctypes.c_uint),
                                 ctypes.POINTER(ctypes.c_uint)]
    lib.XGetGeometry.restype = ctypes.c_int
    lib.XGetWindowAttributes.argtypes = [ctypes.c_void_p, ctypes.c_ulong,
                                         ctypes.POINTER(_XWindowAttributes)]
    lib.XGetWindowAttributes.restype = ctypes.c_int
    lib.XSelectInput.argtypes = [ctypes.c_void_p, ctypes.c_ulong,
                                 ctypes.c_long]
    lib.XNextEvent.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
    lib.XPending.argtypes = [ctypes.c_void_p]
    lib.XPending.restype = ctypes.c_int
    lib.XConnectionNumber.argtypes = [ctypes.c_void_p]
    lib.XConnectionNumber.restype = ctypes.c_int
    lib.XGrabServer.argtypes = [ctypes.c_void_p]
    lib.XUngrabServer.argtypes = [ctypes.c_void_p]
    lib.XChangeSaveSet.argtypes = [ctypes.c_void_p, ctypes.c_ulong,
                                   ctypes.c_int]
    lib.XQueryTree.argtypes = [ctypes.c_void_p, ctypes.c_ulong,
                               ctypes.POINTER(ctypes.c_long),
                               ctypes.POINTER(ctypes.c_long),
                               ctypes.POINTER(ctypes.POINTER(ctypes.c_long)),
                               ctypes.POINTER(ctypes.c_uint)]
    lib.XQueryTree.restype = ctypes.c_int
    lib.XGetWindowProperty.argtypes = [ctypes.c_void_p, ctypes.c_ulong,
                                       ctypes.c_ulong, ctypes.c_long,
                                       ctypes.c_long, ctypes.c_int,
                                       ctypes.c_ulong,
                                       ctypes.POINTER(ctypes.c_ulong),
                                       ctypes.POINTER(ctypes.c_int),
                                       ctypes.POINTER(ctypes.c_ulong),
                                       ctypes.POINTER(ctypes.c_ulong),
                                       ctypes.POINTER(ctypes.c_void_p)]
    lib.XGetWindowProperty.restype = ctypes.c_int
    lib.XFree.argtypes = [ctypes.c_void_p]
    lib._embed_ready = True
    return lib


def _xdisplay(gdk_display):
    if not isinstance(gdk_display, GdkX11.X11Display):
        return None
    ctypes.pythonapi.PyCapsule_GetPointer.restype = ctypes.c_void_p
    ctypes.pythonapi.PyCapsule_GetPointer.argtypes = [ctypes.py_object,
                                                      ctypes.c_char_p]
    ptr = ctypes.pythonapi.PyCapsule_GetPointer(gdk_display.__gpointer__, None)
    libgdk = ctypes.CDLL(ctypes.util.find_library("gdk-3"))
    libgdk.gdk_x11_display_get_xdisplay.argtypes = [ctypes.c_void_p]
    libgdk.gdk_x11_display_get_xdisplay.restype = ctypes.c_void_p
    return libgdk.gdk_x11_display_get_xdisplay(ptr)


def _set_unlock_atom(lib, xd, xid):
    atom = lib.XInternAtom(xd, _UNLOCK_ATOM, False)
    xa_window = lib.XInternAtom(xd, b"WINDOW", False) or 20
    root = lib.XDefaultRootWindow(xd)
    value = ctypes.c_ulong(xid)
    lib.XChangeProperty(xd, root, atom, xa_window, 32, 0,
                        ctypes.byref(value), 1)


def _window_alive(lib, xd, xid):
    root = ctypes.c_ulong()
    x = ctypes.c_int()
    y = ctypes.c_int()
    w = ctypes.c_uint()
    h = ctypes.c_uint()
    bw = ctypes.c_uint()
    depth = ctypes.c_uint()
    return bool(lib.XGetGeometry(xd, xid, ctypes.byref(root),
                                 ctypes.byref(x), ctypes.byref(y),
                                 ctypes.byref(w), ctypes.byref(h),
                                 ctypes.byref(bw), ctypes.byref(depth)))


def _window_size(lib, xd, xid):
    root = ctypes.c_ulong()
    x = ctypes.c_int()
    y = ctypes.c_int()
    w = ctypes.c_uint()
    h = ctypes.c_uint()
    bw = ctypes.c_uint()
    depth = ctypes.c_uint()
    if not lib.XGetGeometry(xd, xid, ctypes.byref(root),
                            ctypes.byref(x), ctypes.byref(y),
                            ctypes.byref(w), ctypes.byref(h),
                            ctypes.byref(bw), ctypes.byref(depth)):
        return None
    return (w.value, h.value)


def _window_map_state(lib, xd, xid):
    if not lib.XGetWindowAttributes(xd, xid,
                                    ctypes.byref(_xget_attrs_instance)):
        return 0
    return _xget_attrs_instance.map_state


class _XCreateWatcher:
    """Watch root CreateNotify for a registered QEMU PID.

    Started when the module is imported, before a domain can map its GTK
    window.  The viewer registers its QEMU PID later; buffered CreateNotify
    candidates are matched at that point, so the initial window is caught
    even though the viewer attaches after QEMU starts.
    """

    def __init__(self):
        self.lib = _xlib()
        self.dpy = self.lib.XOpenDisplay(None)
        if not self.dpy:
            raise RuntimeError("cannot open X display")
        # Raw X errors on a closing QEMU window must not exit the process.
        self.lib.XSetErrorHandler(
            ctypes.cast(self.lib._silent_handler, ctypes.c_void_p))
        self.root = self.lib.XDefaultRootWindow(self.dpy)
        self.lib.XSelectInput(self.dpy, self.root, _SUBSTRUCTURE_NOTIFY_MASK)
        self._pid_atom = self.lib.XInternAtom(self.dpy, b"_NET_WM_PID", False)
        self._name_atom = self.lib.XInternAtom(self.dpy, b"WM_NAME", False)
        self._class_atom = self.lib.XInternAtom(self.dpy, b"WM_CLASS", False)
        self._lock = threading.Lock()
        self._entries = {}
        self._candidates = {}
        self._adopted = set()
        self._wake_r, self._wake_w = os.pipe()
        os.set_blocking(self._wake_r, False)
        os.set_blocking(self._wake_w, False)
        self._thread = threading.Thread(
            target=self._run, name="vmm-x-create-watcher", daemon=True)
        self._thread.start()

    def register(self, pid, vm_name, callback, width=0, height=0):
        with self._lock:
            self._entries[pid] = (vm_name, callback, width, height)
        try:
            os.write(self._wake_w, b"1")
        except OSError:
            pass

    def unregister(self, pid):
        with self._lock:
            self._entries.pop(pid, None)

    def arm(self, win, width=0, height=0):
        """Grab the server briefly, size and unmap WIN before it can flash."""
        self.lib.XGrabServer(self.dpy)
        if width > 1 and height > 1:
            self.lib.XResizeWindow(self.dpy, win, width, height)
        self.lib.XUnmapWindow(self.dpy, win)
        self.lib.XFlush(self.dpy)
        self.lib.XUngrabServer(self.dpy)

    def _run(self):
        buf = ctypes.create_string_buffer(256)
        xfd = self.lib.XConnectionNumber(self.dpy)
        while True:
            try:
                readable, _, _ = select.select(
                    [xfd, self._wake_r], [], [])
            except InterruptedError:
                continue
            if self._wake_r in readable:
                try:
                    os.read(self._wake_r, 4096)
                except OSError:
                    pass
                self._scan()
            if xfd not in readable:
                continue
            while self.lib.XPending(self.dpy):
                self.lib.XNextEvent(self.dpy, buf)
                ev = ctypes.cast(buf, ctypes.POINTER(_XAnyEvent)).contents
                if ev.type == _CREATE_NOTIFY:
                    cev = ctypes.cast(
                        buf, ctypes.POINTER(_XCreateWindowEvent)).contents
                    if cev.parent == self.root and not cev.override_redirect:
                        self._watch(cev.window)
                elif ev.type == _PROPERTY_NOTIFY:
                    pev = ctypes.cast(
                        buf, ctypes.POINTER(_XPropertyEvent)).contents
                    with self._lock:
                        candidate = pev.window in self._candidates
                    if candidate:
                        self._check(pev.window)
                elif ev.type == _CONFIGURE_NOTIFY:
                    cev = ctypes.cast(
                        buf, ctypes.POINTER(_XConfigureEvent)).contents
                    with self._lock:
                        candidate = cev.window in self._candidates
                    if candidate:
                        self._check(cev.window)
                elif ev.type == _BUTTON_PRESS:
                    # A click on the foreign QEMU child goes straight to it;
                    # GTK never sees it, so restore X input focus here.
                    self.lib.XSetInputFocus(self.dpy, ev.window, 2, 0)
                    self.lib.XFlush(self.dpy)
                elif ev.type == _DESTROY_NOTIFY:
                    dev = ctypes.cast(
                        buf, ctypes.POINTER(_XDestroyWindowEvent)).contents
                    with self._lock:
                        self._candidates.pop(dev.window, None)

    def _scan(self):
        for win in self._root_children():
            self._watch(win)
        with self._lock:
            candidates = list(self._candidates)
        for win in candidates:
            self._check(win)

    def _watch(self, win):
        with self._lock:
            if win in self._candidates or win in self._adopted:
                return
            known_pid = self._window_pid(win) in self._entries
        if not known_pid and b"qemu" not in self._window_class(win).lower():
            # Do not install property masks on every window on the display.
            return
        with self._lock:
            self._candidates[win] = time.monotonic()
        self.lib.XSelectInput(self.dpy, win,
                              _PROPERTY_CHANGE_MASK | _STRUCTURE_NOTIFY_MASK)
        self._check(win)

    def _check(self, win):
        pid = self._window_pid(win)
        if not pid:
            return
        with self._lock:
            entry = self._entries.get(pid)
        if not entry:
            return
        vm_name, callback, width, height = entry
        title = self._window_title(win)
        prefix = ("QEMU (%s)" % vm_name).encode()
        if title and not title.startswith(prefix):
            return
        if not title:
            size = _window_size(self.lib, self.dpy, win)
            if not size or size[0] < 64 or size[1] < 64:
                return
        with self._lock:
            if win in self._adopted:
                return
            self._adopted.add(win)
            self._candidates.pop(win, None)
        try:
            callback(win, width, height)
        except Exception as e:
            log.debug("Create watcher callback failed: %s", e)

    def _children(self, win):
        rret = ctypes.c_long()
        pret = ctypes.c_long()
        wins = ctypes.POINTER(ctypes.c_long)()
        nwins = ctypes.c_uint()
        if not self.lib.XQueryTree(self.dpy, win, ctypes.byref(rret),
                                   ctypes.byref(pret), ctypes.byref(wins),
                                   ctypes.byref(nwins)):
            return []
        try:
            return [wins[i] for i in range(nwins.value)]
        finally:
            self.lib.XFree(wins)

    def _root_children(self):
        out = []
        for win in self._children(self.root):
            out.append(win)
            # Reparenting WMs wrap clients in a frame.
            out.extend(self._children(win))
        return out

    def _prop(self, win, atom):
        rtype = ctypes.c_ulong()
        rfmt = ctypes.c_int()
        nitems = ctypes.c_ulong()
        after = ctypes.c_ulong()
        data = ctypes.c_void_p()
        if self.lib.XGetWindowProperty(
                self.dpy, win, atom, 0, 128, 0, 0,
                ctypes.byref(rtype), ctypes.byref(rfmt),
                ctypes.byref(nitems), ctypes.byref(after),
                ctypes.byref(data)) != 0 or not data:
            return None
        try:
            width = (ctypes.sizeof(ctypes.c_long)
                     if rfmt.value == 32 else 1)
            return ctypes.string_at(data, nitems.value * width)
        finally:
            self.lib.XFree(data)

    def _window_pid(self, win):
        raw = self._prop(win, self._pid_atom)
        if not raw or len(raw) < ctypes.sizeof(ctypes.c_long):
            return None
        return ctypes.c_ulong.from_buffer_copy(raw).value & 0xFFFFFFFF

    def _window_title(self, win):
        raw = self._prop(win, self._name_atom)
        return raw or b""

    def _window_class(self, win):
        raw = self._prop(win, self._class_atom)
        return raw or b""


_create_watcher = None
_create_watcher_lock = threading.Lock()


def get_create_watcher():
    global _create_watcher
    with _create_watcher_lock:
        if _create_watcher is False:
            return None
        if _create_watcher is not None:
            return _create_watcher
        try:
            _create_watcher = _XCreateWatcher()
        except Exception as e:
            log.warning("X create watcher unavailable: %s", e)
            _create_watcher = False
            return None
        return _create_watcher


class GtkEmbedSpiceViewer(SpiceViewer):
    """SPICE session with QEMU's GTK window as the video surface."""

    def __init__(self, vm, ginfo):
        if GI_GDKX11_IMPORT_ERROR:
            raise RuntimeError(
                "GTK console embedding requires GdkX11: %s"
                % GI_GDKX11_IMPORT_ERROR)

        SpiceViewer.__init__(self, vm, ginfo)

        self._qemu_pid = None
        self._qemu_xid = None
        self._reparented = False
        self._toplevel_focus_hooked = False
        self._window_check_id = None
        self._gtk_viewport = None
        self._drawing_area = None
        self._resize_widget = None
        self._create_watcher = None

        self._spice_gidx = None
        self._find_spice_graphics_device()

        # Start the session now so the DisplayChannel arrives while the
        # window is still hidden by the shim.
        self._create_spice_session()
        self._open_spice()

    ###################
    # Private helpers #
    ###################

    def _create_spice_session(self):
        if self._spice_session is not None:
            return
        if _vw.SPICE_GTK_IMPORT_ERROR:
            log.warning("SPICE not available: %s", _vw.SPICE_GTK_IMPORT_ERROR)
            return

        try:
            session = _vw.SpiceClientGLib.Session()
            _vw.SpiceClientGLib.set_session_option(session)
            gtk_session = _vw.SpiceClientGtk.GtkSession.get(session)
            gtk_session.set_property("auto-clipboard", True)
            _vw._SIGS.connect(session, "channel-new", self._channel_new_cb)
            self._spice_session = session

            try:
                self._usbdev_manager = \
                    _vw.SpiceClientGLib.UsbDeviceManager.get(session)
                _vw._SIGS.connect(self._usbdev_manager, "auto-connect-failed",
                                  self._usbdev_redirect_error)
                _vw._SIGS.connect(self._usbdev_manager, "device-error",
                                  self._usbdev_redirect_error)
                from .. import usb_redirect
                usb_redirect.ensure_cache(self._usbdev_manager)
                if self.config.get_auto_usbredir():
                    gtk_session.set_property("auto-usbredir", True)
            except Exception:
                self._usbdev_manager = None
                log.debug("Error initializing spice usb device manager",
                          exc_info=True)
        except Exception as e:
            log.error("Failed to create SPICE session: %s", e)

    def _find_spice_graphics_device(self):
        try:
            for gdev in self._vm.xmlobj.devices.graphics:
                if gdev.type == "spice":
                    self._spice_gidx = gdev.get_xml_idx()
                    break
        except Exception:
            pass

    def _init_display(self):
        display = Gtk.DrawingArea()
        display.set_size_request(640, 480)
        self._set_display(display)

    def _get_spice_fd_for_open(self):
        if self._spice_gidx is None:
            self._find_spice_graphics_device()
        if self._spice_gidx is None:
            return None
        if self._ginfo.need_tunnel():
            return self._tunnels.open_new()
        if self._vm.conn.is_remote():
            return None
        if not self._vm.conn.support.domain_open_graphics():
            return None
        try:
            return self._vm.open_graphics_fd(self._spice_gidx)
        except Exception:
            log.debug("Failed to get SPICE fd", exc_info=True)
            return None

    def _get_fd_for_open(self):
        # The session was opened in __init__; _open() must not reopen it.
        return None

    def _open_spice(self):
        if not self._spice_session:
            return
        fd = self._get_spice_fd_for_open()
        if fd is None:
            log.warning("No SPICE fd; USB and agent channels unavailable")
            return
        self._spice_session.open_fd(fd)

    def _channel_open_fd_request(self, channel, tls_ignore):
        if not self._tunnels:
            return
        channel.connect_after("channel-event", self._fd_channel_event_cb)
        fd = self._get_spice_fd_for_open()
        if fd is not None:
            try:
                channel.open_fd(fd)
            except Exception:
                log.error("SPICE channel.open_fd failed", exc_info=True)
        else:
            log.warning("No SPICE fd for channel")

    def _channel_new_cb(self, session, channel):
        if (isinstance(channel, _vw.SpiceClientGLib.DisplayChannel)
                and not self._display):
            if channel.get_property("channel-id") != 0:
                return
            self._channels.add(channel)
            _vw._SIGS.connect(channel, "open-fd",
                              self._channel_open_fd_request)
            self._init_gtk_display_reparent()
            return

        SpiceViewer._channel_new_cb(self, session, channel)

    def _agent_connected_cb(self, src, val):
        if val:
            self.emit("agent-connected")

    ##################################
    # GTK window discovery/reparent #
    ##################################

    def _init_gtk_display_reparent(self):
        self._init_display()
        self._qemu_pid = self._discover_qemu_pid()
        self._create_gtk_display_widget()
        self._register_create_watcher()
        self._arm_window_check()

    def _register_create_watcher(self):
        if not self._qemu_pid:
            return
        watcher = get_create_watcher()
        if not watcher:
            return
        width = height = 0
        if self._gtk_viewport:
            alloc = self._gtk_viewport.get_allocation()
            width, height = alloc.width, alloc.height
            if width <= 1 or height <= 1:
                top = self._gtk_viewport.get_toplevel()
                if top:
                    alloc = top.get_allocation()
                    width, height = alloc.width, alloc.height
        self._create_watcher = watcher
        watcher.register(self._qemu_pid, self._vm.get_name(),
                         self._on_qemu_window_created, width, height)

    def _unregister_create_watcher(self):
        watcher = getattr(self, "_create_watcher", None)
        if watcher and self._qemu_pid:
            watcher.unregister(self._qemu_pid)
        self._create_watcher = None

    def _on_qemu_window_created(self, win, width, height):
        if self._reparented:
            return
        watcher = getattr(self, "_create_watcher", None)
        if not watcher:
            return
        try:
            # Size and unmap before the main loop can paint the standalone
            # window, so its first mapped frame is the VMM console size.
            watcher.arm(win, width, height)
            GLib.idle_add(self._adopt_created_window, win)
        except Exception as e:
            log.debug("Could not arm created QEMU window: %s", e)

    def _adopt_created_window(self, win):
        if self._reparented:
            return False
        self._qemu_xid = win
        if self._reparent_gtk_window(map_window=True):
            self._cancel_window_check()
            self.emit("connected")
        else:
            self._qemu_xid = None
        return False

    def _discover_qemu_pid(self):
        pid = self._read_pid_file(self._find_pid_file())
        if pid:
            try:
                os.kill(pid, 0)
                return pid
            except OSError:
                pass
        return self._find_qemu_pid_by_name()

    def _find_pid_file(self):
        name = self._vm.get_name()
        uid = os.getuid()
        for path in (
            "/var/run/libvirt/qemu/%s.pid" % name,
            "/var/run/libvirt/qemu/%s.pidfile" % name,
            "/run/libvirt/qemu/%s.pid" % name,
            "/run/user/%d/libvirt/qemu/run/%s.pid" % (uid, name),
            "/run/user/%d/libvirt/qemu/%s.pid" % (uid, name),
            "/run/user/%d/libvirt/qemu/%s.pidfile" % (uid, name),
        ):
            if os.path.isfile(path):
                return path
        return None

    def _read_pid_file(self, path):
        if not path:
            return None
        try:
            with open(path, "r", encoding="utf-8") as f:
                content = f.read().strip()
            return int(content) if content.isdigit() else None
        except OSError:
            return None

    def _find_qemu_pid_by_name(self):
        # A prefix match can hit another VM's pid file or process.
        guest_re = re.compile(r"^guest=%s(,|$)" % re.escape(self._vm.get_name()))
        skip = {os.getpid(), os.getppid()}
        try:
            for entry in os.listdir("/proc"):
                if not entry.isdigit() or int(entry) in skip:
                    continue
                try:
                    with open("/proc/%s/cmdline" % entry, "rb") as f:
                        cmdline = f.read()
                    if b"qemu-system" not in cmdline:
                        continue
                    if guest_re.search(cmdline.decode("utf-8", "ignore")):
                        return int(entry)
                except OSError:
                    continue
        except OSError:
            pass
        return None

    def _check_gtk_window(self):
        if self._reparented:
            return False
        # Re-discover both every tick: a domain restart gives QEMU a new
        # PID, hence a new window XID.
        pid = self._discover_qemu_pid() or self._qemu_pid
        xid = self._find_qemu_window_xid(pid) if pid else None
        if not xid:
            return True
        self._qemu_pid = pid
        self._qemu_xid = xid
        if self._reparent_gtk_window(map_window=True):
            self._window_check_id = None
            self.emit("connected")
            return False
        self._qemu_xid = None
        return True

    def _find_qemu_window_xid(self, pid):
        return self._find_qemu_window_xid_raw(pid)

    def _create_gtk_display_widget(self):
        self._gtk_viewport = Gtk.Viewport()
        self._gtk_viewport.set_shadow_type(Gtk.ShadowType.NONE)
        self._gtk_viewport.set_name("vmgr-embed-viewport")
        self._drawing_area = Gtk.DrawingArea()
        self._drawing_area.set_name("vmgr-embed-drawingarea")
        self._drawing_area.set_can_focus(True)
        self._gtk_viewport.add(self._drawing_area)
        self._gtk_viewport.show_all()

        # If the viewport X window dies while the QEMU window is still
        # inside it, QEMU's GDK exits on BadWindow.  Park it first.
        self._gtk_viewport.connect("unrealize", self._on_viewport_unrealize)

        self._display = self._drawing_area
        self.emit("add-display-widget", self._gtk_viewport)

        self._hook_viewport_resize(self._gtk_viewport)
        self._drawing_area.connect("focus-in-event", self._on_console_focus_event)
        self._drawing_area.connect("button-press-event", self._on_console_focus_event)
        self._gtk_viewport.connect("focus-in-event", self._on_console_focus_event)
        self._gtk_viewport.connect("button-press-event", self._on_console_focus_event)

    def _embed_container(self, lib, xd, gwin, w, h):
        """A plain X container inside the viewport, sized by us.

        Reparenting QEMU straight into GTK's viewport window makes GTK and
        X fight over its size on every layout: the guest's mode and the
        drawable disagree by a pixel or two (jitter), and a stale allocation
        leaves the guest on 640x480 with no DISPLAY_CHANGED. GTK only sizes
        the viewport; we size this container and the QEMU child inside it.
        """
        existing = getattr(self, "_embed_container_xid", 0)
        if existing:
            if w > 1 and h > 1:
                lib.XResizeWindow(xd, existing, w, h)
                lib.XFlush(xd)
            return existing
        create_w = w if w > 1 else 640
        create_h = h if h > 1 else 480
        parent = lib.XCreateSimpleWindow(xd, gwin.get_xid(), 0, 0,
                                         create_w, create_h, 0, 0, 0)
        if not parent:
            return 0
        lib.XMapWindow(xd, parent)
        lib.XFlush(xd)
        self._embed_container_xid = parent
        return parent

    def _reparent_gtk_window(self, map_window=True):
        if not self._qemu_xid or not self._gtk_viewport:
            return False

        viewport = self._gtk_viewport
        # Never embed into an unrealized/hidden page: QEMU's first map
        # would be swallowed with no viewable parent, and the poll would
        # keep re-adopting a window nobody can see.
        if not viewport.get_realized():
            viewport.realize()
        gwin = viewport.get_window()
        if gwin is None:
            return False

        lib = _xlib()
        alloc = viewport.get_allocation()
        w = alloc.width if alloc.width > 1 else 640
        h = alloc.height if alloc.height > 1 else 480
        with xerr_guard():
            xd = _xdisplay(viewport.get_display())
            if not xd:
                return False
            parent = self._embed_container(lib, xd, gwin,
                                           alloc.width, alloc.height)
            if not parent:
                return False
            lib.XUnmapWindow(xd, self._qemu_xid)
            if not lib.XReparentWindow(xd, self._qemu_xid, parent, 0, 0):
                return False
            self._reparented = True
            self._hook_toplevel_focus(viewport)

            lib.XSelectInput(xd, self._qemu_xid, _EVENT_MASK)
            # If this process dies, X moves the window to the nearest
            # surviving ancestor instead of destroying it with our tree.
            lib.XChangeSaveSet(xd, self._qemu_xid, _SETMODE_INSERT)
            lib.XFlush(xd)

            if map_window:
                # Lift the shim's map deferral before mapping, otherwise
                # QEMU's own map would be swallowed again.
                _set_unlock_atom(lib, xd, self._qemu_xid)
                if alloc.width > 1 and alloc.height > 1:
                    lib.XResizeWindow(xd, self._qemu_xid, w, h)
                lib.XMapWindow(xd, self._qemu_xid)
                lib.XFlush(xd)
                for _ in range(60):
                    if _window_map_state(lib, xd, self._qemu_xid) != 0:
                        break
                    time.sleep(0.05)
                lib.XSetInputFocus(xd, self._qemu_xid, 2, 0)
                lib.XFlush(xd)
                lib.XSync(xd, False)
        return True

    def _hook_toplevel_focus(self, viewport):
        if self._toplevel_focus_hooked:
            return
        top = viewport.get_toplevel()
        if top is None or top is viewport:
            return
        # The embedded QEMU child owns X input focus; when the VMM window
        # regains focus (alt-tab, menu close), hand it back explicitly.
        top.connect("focus-in-event", self._on_console_focus_event)
        self._toplevel_focus_hooked = True

    def _hook_viewport_resize(self, viewport):
        old = self._resize_widget
        if old is not None and old is not viewport:
            try:
                old.disconnect_by_func(self._on_viewport_size_allocate)
            except TypeError:
                pass
        try:
            viewport.disconnect_by_func(self._on_viewport_size_allocate)
        except TypeError:
            pass
        viewport.connect("size-allocate", self._on_viewport_size_allocate)
        self._resize_widget = viewport

    def _on_viewport_size_allocate(self, widget, allocation):
        if (self._qemu_xid and allocation.width > 1
                and allocation.height > 1):
            self._resize_qemu_window(widget)

    def _resize_qemu_window(self, viewport):
        if not self._qemu_xid or not self._reparented:
            return
        alloc = viewport.get_allocation()
        if alloc.width <= 1 or alloc.height <= 1:
            return
        lib = _xlib()
        with xerr_guard():
            xd = _xdisplay(viewport.get_display())
            if not xd:
                return
            container = getattr(self, "_embed_container_xid", 0)
            if container:
                lib.XResizeWindow(xd, container, alloc.width, alloc.height)
            lib.XResizeWindow(xd, self._qemu_xid, alloc.width, alloc.height)
            lib.XFlush(xd)

    def _on_console_focus_event(self, widget, *args):
        if not self._qemu_xid or not self._reparented:
            return False
        try:
            time.sleep(0.01)
            lib = _xlib()
            with xerr_guard():
                xd = _xdisplay(widget.get_display())
                if not xd:
                    return False
                lib.XSetInputFocus(xd, self._qemu_xid, 2, 0)
                lib.XFlush(xd)
                lib.XSync(xd, False)
        except Exception as e:
            log.debug("Focus handoff failed: %s", e)
        return False

    def _on_viewport_unrealize(self, viewport):
        ignore = viewport
        if self._reparented and self._qemu_xid:
            self._unreparent_gtk_window()
            # The console page can come back (page switch, domain restart).
            # Keep a poll armed so the window is re-embedded; _close and
            # _cleanup cancel it when the viewer really goes away.
            self._arm_window_check()

    def _arm_window_check(self):
        if self._window_check_id is None:
            self._window_check_id = GObject.timeout_add(
                500, self._check_gtk_window)

    def _cancel_window_check(self):
        if self._window_check_id:
            GObject.source_remove(self._window_check_id)
            self._window_check_id = None

    def _unreparent_gtk_window(self):
        if not self._reparented or not self._qemu_xid:
            return
        self._cancel_window_check()
        if self._resize_widget:
            try:
                self._resize_widget.disconnect_by_func(
                    self._on_viewport_size_allocate)
            except TypeError:
                pass
            self._resize_widget = None

        xd = None
        try:
            viewport = self._gtk_viewport
            lib = _xlib()
            with xerr_guard():
                xd = _xdisplay(viewport.get_display()) if viewport else None
                if xd and _window_alive(lib, xd, self._qemu_xid):
                    # Hand the window back to root before our tree dies.
                    lib.XChangeSaveSet(xd, self._qemu_xid, _SETMODE_DELETE)
                    lib.XUnmapWindow(xd, self._qemu_xid)
                    lib.XReparentWindow(xd, self._qemu_xid,
                                        lib.XDefaultRootWindow(xd), 0, 0)
                    _set_unlock_atom(lib, xd, self._qemu_xid)
                    lib.XMapWindow(xd, self._qemu_xid)
                    lib.XFlush(xd)
                    lib.XSync(xd, False)
        except Exception as e:
            log.error("Error unparenting QEMU window: %s", e)
        finally:
            self._reparented = False
            container = getattr(self, "_embed_container_xid", 0)
            if xd and container:
                try:
                    lib.XDestroyWindow(xd, container)
                except Exception:
                    pass
                self._embed_container_xid = 0

    def _find_qemu_window_xid_raw(self, pid):
        lib = _xlib()
        disp = lib.XOpenDisplay(None)
        if not disp:
            log.error("Could not open X display for QEMU window search")
            return None
        try:
            with xerr_guard():
                root = lib.XDefaultRootWindow(disp)
                pid_atom = lib.XInternAtom(disp, b"_NET_WM_PID", True)
                name_atom = lib.XInternAtom(disp, b"WM_NAME", True)
                if not pid_atom or not name_atom:
                    return None

                def _prop(win, atom):
                    rtype = ctypes.c_ulong()
                    rfmt = ctypes.c_int()
                    nitems = ctypes.c_ulong()
                    after = ctypes.c_ulong()
                    data = ctypes.c_void_p()
                    if lib.XGetWindowProperty(
                            disp, win, atom, 0, 128, 0, 0,
                            ctypes.byref(rtype), ctypes.byref(rfmt),
                            ctypes.byref(nitems), ctypes.byref(after),
                            ctypes.byref(data)) != 0 or not data:
                        return None
                    try:
                        # Format 32 is an array of long, 8 bytes on LP64.
                        width = (ctypes.sizeof(ctypes.c_long)
                                 if rfmt.value == 32 else 1)
                        return ctypes.string_at(data, nitems.value * width)
                    finally:
                        lib.XFree(data)

                def _children(win):
                    rret = ctypes.c_long()
                    pret = ctypes.c_long()
                    wins = ctypes.POINTER(ctypes.c_long)()
                    nwins = ctypes.c_uint()
                    if lib.XQueryTree(disp, win, ctypes.byref(rret),
                                      ctypes.byref(pret), ctypes.byref(wins),
                                      ctypes.byref(nwins)) == 0:
                        return []
                    try:
                        return [wins[i] for i in range(nwins.value)]
                    finally:
                        lib.XFree(wins)

                toplevels = []
                for win in _children(root):
                    toplevels.append(win)
                    # Reparenting WMs wrap clients in a frame.
                    toplevels.extend(_children(win))

                prefix = ("QEMU (%s)" % self._vm.get_name()).encode()
                for win in toplevels:
                    raw_pid = _prop(win, pid_atom)
                    # Format 32 data is an array of long, 8 bytes on LP64.
                    if (not raw_pid or len(raw_pid) < ctypes.sizeof(ctypes.c_long)
                            or ctypes.c_ulong.from_buffer_copy(
                                raw_pid).value & 0xFFFFFFFF != pid):
                        continue
                    title = _prop(win, name_atom)
                    # Never attach to QEMU's 10x10 helper windows.
                    if title and title.startswith(prefix):
                        return int(win)
                return None
        except Exception as e:
            log.error("Error finding QEMU window: %s", e)
            return None
        finally:
            lib.XCloseDisplay(disp)

    #########################
    # Viewer API overrides #
    #########################

    def _is_open(self):
        return self._reparented and self._qemu_xid is not None

    def _close(self):
        self._unreparent_gtk_window()
        SpiceViewer._close(self)

    def _cleanup(self):
        self._unreparent_gtk_window()
        self._unregister_create_watcher()
        self._cancel_window_check()
        SpiceViewer._cleanup(self)

    def _open_host(self):
        # Session and fd are opened eagerly; DisplayChannel drives reparent.
        pass

    def _open_fd(self, fd):
        if fd is not None and self._spice_session:
            self._spice_session.open_fd(fd)

    def _connect_display_signals(self):
        pass

    def _set_grab_keys(self, keys):
        pass

    def _send_keys(self, keys):
        dom = self._vm.get_backend()
        keycodes = []
        for k in keys:
            code = _GDK_KEYVAL_NAME_TO_LINUX_KEYCODE.get(k)
            if code is None:
                log.warning("send-key: unknown key name %r", k)
                return False
            keycodes.append(code)
        try:
            dom.sendKey(libvirt.VIR_KEYCODE_SET_LINUX, 100, keycodes,
                        len(keycodes), 0)
        except Exception as e:
            log.debug("send-key failed: %s", e)
            return False
        return True

    def _set_username(self, cred):
        pass

    def _set_password(self, cred):
        pass

    def _get_scaling(self):
        return False

    def _set_scaling(self, scaling):
        pass

    def _set_resizeguest(self, val):
        pass

    def _get_resizeguest(self):
        return False

    def _get_resizeguest_warning(self):
        return _("GTK viewer does not support resize guest")

    def _get_preferred_size(self):
        if self._reparented and self._qemu_xid:
            try:
                lib = _xlib()
                with xerr_guard():
                    xd = _xdisplay(self._gtk_viewport.get_display())
                    size = _window_size(lib, xd, self._qemu_xid) if xd else None
                if size and size[0] > 1 and size[1] > 1:
                    return size
            except Exception:
                pass
        return self._desktop_resolution

    def _get_pixbuf(self):
        if not (self._reparented and self._qemu_xid):
            raise RuntimeError(_("The console is not running"))
        gwin = GdkX11.X11Window.foreign_new_for_display(
            self._gtk_viewport.get_display(), self._qemu_xid)
        try:
            pb = Gdk.pixbuf_get_from_window(
                gwin, 0, 0, gwin.get_width(), gwin.get_height())
        finally:
            gwin.destroy()
        if pb is None:
            raise RuntimeError(_("Unable to read the console pixels"))
        return pb
