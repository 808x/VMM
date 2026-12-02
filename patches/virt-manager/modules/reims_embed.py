# Copyright 2026
#
# This work is licensed under the GNU GPLv2 or later.
# See the COPYING file in the top-level directory.
"""Embed the reims-vgpu SDL window into the virt-manager console.

The VM runs QEMU with -display none and a reims-graphics-pci device.
Unlike a GTK console, reims-vgpu opens its own SDL X11 toplevel titled
"Reims vGPU".  We find that window by WM_CLASS and _NET_WM_PID, reparent
it into the console's GtkViewport, mirror viewport resizes to it, and
hand focus to it when the console is clicked.

The reims-embed-shim.so LD_PRELOAD library holds SDL's map until the
_VIRTMGR_GTK_UNLOCK root property confirms the reparent, so the window
never flashes as a standalone toplevel.
"""

import ctypes
import os
import re
import time

from gi.repository import Gdk
from gi.repository import GdkX11
from gi.repository import GObject
from gi.repository import Gtk

from virtinst import log

from .gtk_embed import (
    _EVENT_MASK,
    _SETMODE_DELETE,
    _SETMODE_INSERT,
    _set_unlock_atom,
    _window_alive,
    _window_map_state,
    _window_size,
    _xdisplay,
    _xlib,
    xerr_guard,
)
from .viewers import Viewer
from .. import usb_hostdev
from .. import usb_redirect


_LONG = ctypes.c_long
_ULONG = ctypes.c_ulong
_PTR = ctypes.c_void_p
_CW_OVERRIDE_REDIRECT = 1 << 9


class _XSetWindowAttributes(ctypes.Structure):
    _fields_ = [
        ("background_pixmap", _ULONG), ("background_pixel", _ULONG),
        ("border_pixmap", _ULONG), ("border_pixel", _ULONG),
        ("bit_gravity", ctypes.c_int), ("win_gravity", ctypes.c_int),
        ("backing_store", ctypes.c_int), ("backing_planes", _ULONG),
        ("backing_pixel", _ULONG), ("save_under", ctypes.c_int),
        ("event_mask", _LONG), ("do_not_propagate_mask", _LONG),
        ("override_redirect", ctypes.c_int), ("colormap", _ULONG),
        ("cursor", _ULONG),
    ]


def _prepare(lib):
    """Bind the extra Xlib calls we use beyond gtk_embed's setup."""
    if getattr(lib, "_reims_ready", False):
        return
    lib.XChangeWindowAttributes.argtypes = [
        _PTR, _ULONG, _ULONG, ctypes.POINTER(_XSetWindowAttributes)]
    lib.XMoveWindow.argtypes = [_PTR, _ULONG, ctypes.c_int, ctypes.c_int]
    lib.XRaiseWindow.argtypes = [_PTR, _ULONG]
    lib.XSetTransientForHint.argtypes = [_PTR, _ULONG, _ULONG]
    lib.XCreateSimpleWindow.argtypes = [
        _PTR, _ULONG, ctypes.c_int, ctypes.c_int, ctypes.c_uint,
        ctypes.c_uint, ctypes.c_uint, _ULONG, _ULONG]
    lib.XCreateSimpleWindow.restype = _ULONG
    lib.XDestroyWindow.argtypes = [_PTR, _ULONG]
    lib._reims_ready = True


def _prop(lib, dpy, win, name):
    atom = lib.XInternAtom(dpy, name, True)
    if not atom:
        return None
    rtype = _ULONG()
    rfmt = ctypes.c_int()
    n = _ULONG()
    after = _ULONG()
    data = ctypes.c_void_p()
    if lib.XGetWindowProperty(dpy, win, atom, 0, 128, 0, 0,
                              ctypes.byref(rtype), ctypes.byref(rfmt),
                              ctypes.byref(n), ctypes.byref(after),
                              ctypes.byref(data)) != 0 or not data.value:
        return None
    try:
        width = ctypes.sizeof(_LONG) if rfmt.value == 32 else 1
        return ctypes.string_at(data, n.value * width)
    finally:
        lib.XFree(data)


def _children(lib, dpy, win):
    # gtk_embed's Xlib bindings declare XQueryTree's window pointers as
    # c_long, not c_ulong; match them or ctypes rejects the arguments.
    root = _LONG()
    parent = _LONG()
    kids = ctypes.POINTER(_LONG)()
    nkids = ctypes.c_uint()
    if not lib.XQueryTree(dpy, win, ctypes.byref(root), ctypes.byref(parent),
                          ctypes.byref(kids), ctypes.byref(nkids)):
        return []
    try:
        return [kids[i] for i in range(nkids.value)]
    finally:
        lib.XFree(kids)


class ReimsEmbedViewer(Viewer):
    """Console viewer that hosts reims-vgpu's SDL window."""

    def __init__(self, vm, ginfo):
        Viewer.__init__(self, vm, ginfo)
        self._qemu_pid = None
        self._qemu_xid = None
        self._reparented = False
        self._window_check_id = None
        self._geom_poll_id = None
        self._viewport = None
        self._resize_widget = None
        self._container = None
        # The USB menu expects a spice-shaped manager. Reims guests cannot
        # use SPICE, so back it with libvirt USB hostdev attach/detach.
        self._usbdev_manager = usb_hostdev.UsbHostdevManager(vm)

    #################
    # Viewer internals
    #################

    def _open(self):
        self._init_display()
        self._arm_window_check()

    def _close(self):
        self._unreparent_window()
        self._cancel_window_check()
        if self._geom_poll_id:
            GObject.source_remove(self._geom_poll_id)
            self._geom_poll_id = None
        if self._usbdev_manager is not None:
            self._usbdev_manager.cleanup()
            self._usbdev_manager = None

    def _is_open(self):
        return self._reparented and self._qemu_xid is not None

    def _connect_display_signals(self):
        pass

    def _open_host(self):
        pass

    def _open_fd(self, fd):
        pass

    def _set_password(self, val):
        pass

    def _set_username(self, val):
        pass

    def _send_keys(self, keys):
        return False

    def _get_grab_keys(self):
        return ""

    def _set_grab_keys(self, keys):
        pass

    def _set_scaling(self, val):
        pass

    def _set_resizeguest(self, val):
        pass

    def _get_resizeguest_warning(self):
        return _("Reims console does not support resize guest")

    def _get_usb_widget(self):
        """Widget behind "All devices", in place of spice-gtk's USB widget."""
        manager = self._usbdev_manager
        if manager is None:
            return None

        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)

        class _Err:
            def show_err(self, msg):
                log.error("USB redirection: %s", msg)

        err = _Err()
        for dev in usb_redirect.list_devices(manager):
            chk = Gtk.CheckButton(label=usb_redirect.menu_label(dev))
            chk.set_tooltip_text(usb_redirect.device_tooltip(manager, dev))
            chk.set_active(usb_redirect.is_connected(manager, dev))
            chk.connect("toggled", usb_redirect.toggle_device,
                        manager, err, dev)
            box.pack_start(chk, False, False, 0)
        box.show_all()
        return box

    def _has_usb_redirection(self):
        return False

    def _get_preferred_size(self):
        return self._desktop_resolution

    def _get_pixbuf(self):
        if not (self._reparented and self._qemu_xid):
            raise RuntimeError(_("The console is not running"))
        gwin = GdkX11.X11Window.foreign_new_for_display(
            self._viewport.get_display(), self._qemu_xid)
        try:
            pb = Gdk.pixbuf_get_from_window(
                gwin, 0, 0, gwin.get_width(), gwin.get_height())
        finally:
            gwin.destroy()
        if pb is None:
            raise RuntimeError(_("Unable to read the console pixels"))
        return pb

    ########################
    # Window discovery
    ########################

    def _discover_qemu_pid(self):
        name = self._vm.get_name()
        uid = os.getuid()
        for path in (
            "/var/run/libvirt/qemu/%s.pid" % name,
            "/run/libvirt/qemu/%s.pid" % name,
            "/run/user/%d/libvirt/qemu/run/%s.pid" % (uid, name),
            "/run/user/%d/libvirt/qemu/%s.pid" % (uid, name),
        ):
            if os.path.isfile(path):
                try:
                    with open(path, "r", encoding="utf-8") as f:
                        content = f.read().strip()
                    if content.isdigit():
                        return int(content)
                except OSError:
                    pass
        try:
            for entry in os.listdir("/proc"):
                if not entry.isdigit():
                    continue
                try:
                    with open("/proc/%s/cmdline" % entry, "rb") as f:
                        cmd = f.read()
                    if b"qemu-system" not in cmd or b"-display none" not in cmd:
                        continue
                    if b"reims-graphics-pci" in cmd:
                        return int(entry)
                except OSError:
                    continue
        except OSError:
            pass
        return None

    def _find_reims_xid(self, pid):
        lib = _xlib()
        dpy = lib.XOpenDisplay(None)
        if not dpy:
            return None
        xid = None
        try:
            with xerr_guard():
                root = lib.XDefaultRootWindow(dpy)
                # Recurse through entire tree to find reims-vgpu window
                def search(win):
                    cls = _prop(lib, dpy, win, b"WM_CLASS")
                    if cls and b"reims-vgpu" in cls:
                        if pid is not None:
                            raw = _prop(lib, dpy, win, b"_NET_WM_PID")
                            if (not raw or len(raw) < ctypes.sizeof(_LONG)
                                    or ctypes.c_ulong.from_buffer_copy(raw).value
                                    & 0xFFFFFFFF != pid):
                                return None
                        return win
                    return None

                def recurse(win):
                    result = search(win)
                    if result:
                        return result
                    kids = _children(lib, dpy, win)
                    for kid in kids:
                        result = recurse(kid)
                        if result:
                            return result
                    return None

                xid = recurse(lib.XDefaultRootWindow(dpy))
        except Exception as e:
            log.debug("Reims window search failed: %s", e)
        finally:
            lib.XCloseDisplay(dpy)
        return xid

    ########################
    # Widget setup
    ########################

    def _init_display(self):
        # console-gfx-viewport is already a GtkViewport. Adding another
        # one here gives GTK two scroll handlers over the SDL child, which
        # swallows wheel events and makes trackpad scrolling jittery.
        # A plain box has no scroll semantics.
        self._viewport = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        self._viewport.set_name("vmgr-reims-viewport")
        area = Gtk.DrawingArea()
        area.set_name("vmgr-reims-drawingarea")
        area.set_can_focus(True)
        area.set_app_paintable(True)
        self._viewport.add(area)
        self._viewport.show_all()

        self._display = area
        self.emit("add-display-widget", self._viewport)

        # Create the SDL container as a child of the graphics widget now,
        # while the console is open before the VM starts. SDL wraps this
        # XID at creation, so it is born inside GTK's hierarchy with no
        # post-map reparent (which broke input). Publish it so
        # reims_container adopts it instead of making its own.
        self._create_xchild(area)

        self._hook_resize(area)
        self._viewport.connect("unrealize", self._on_viewport_unrealize)

    def _create_xchild(self, area):
        lib = _xlib()
        _prepare(lib)
        xd = _xdisplay(area.get_display())
        if not xd or not isinstance(area.get_window(), GdkX11.X11Window):
            return
        parent = area.get_window().get_xid()
        alloc = area.get_allocation()
        w = alloc.width if alloc.width > 1 else 640
        h = alloc.height if alloc.height > 1 else 480
        # Black background, no border. Child of the GTK graphics widget.
        child = lib.XCreateSimpleWindow(xd, parent, 0, 0, w, h, 0, 0, 0)
        if not child:
            return
        lib.XMapWindow(xd, child)
        atom = lib.XInternAtom(xd, b"_REIMS_EMBED_PARENT", False)
        xa_window = lib.XInternAtom(xd, b"WINDOW", False) or 20
        value = _ULONG(child)
        lib.XChangeProperty(xd, lib.XDefaultRootWindow(xd), atom,
                            xa_window, 32, 0, ctypes.byref(value), 1)
        lib.XFlush(xd)
        self._qemu_xid = child
        log.debug("reims graphics child 0x%x (parent 0x%x)" % (child, parent))

    def _hook_resize(self, viewport):
        old = self._resize_widget
        if old is not None and old is not viewport:
            try:
                old.disconnect_by_func(self._on_size_allocate)
            except TypeError:
                pass
        try:
            viewport.disconnect_by_func(self._on_size_allocate)
        except TypeError:
            pass
        viewport.connect("size-allocate", self._on_size_allocate)
        self._resize_widget = viewport

    def _on_size_allocate(self, widget, allocation):
        if self._qemu_xid and allocation.width > 1 and allocation.height > 1:
            self._resize_child(widget)

    def _resize_child(self, widget):
        if not self._reparented or not self._qemu_xid:
            return
        alloc = widget.get_allocation()
        if alloc.width <= 1 or alloc.height <= 1:
            return
        lib = _xlib()
        _prepare(lib)
        with xerr_guard():
            xd = _xdisplay(widget.get_display())
            if not xd:
                return
            # Sync the raw X child to GTK's geometry so SDL gets
            # ConfigureNotify when the console is resized.
            lib.XResizeWindow(xd, self._qemu_xid, alloc.width, alloc.height)
            lib.XFlush(xd)

    def _on_focus(self, widget, *args):
        ignore = args
        if not self._reparented or not self._qemu_xid:
            return False
        try:
            lib = _xlib()
            with xerr_guard():
                xd = _xdisplay(widget.get_display())
                if not xd:
                    return False
                lib.XSetInputFocus(xd, self._qemu_xid, 2, 0)
                lib.XFlush(xd)
                lib.XSync(xd, False)
        except Exception as e:
            log.debug("Reims focus handoff failed: %s", e)
        return False

    ########################
    # Reparenting
    ########################

    def _arm_window_check(self):
        if self._window_check_id is None:
            self._window_check_id = GObject.timeout_add(500, self._check_window)

    def _cancel_window_check(self):
        if self._window_check_id:
            GObject.source_remove(self._window_check_id)
            self._window_check_id = None

    def _poll_geometry(self):
        if not self._reparented or not self._qemu_xid:
            return True
        lib = _xlib()
        _prepare(lib)
        xd = _xdisplay(self._viewport.get_display()) if self._viewport else None
        if not xd:
            return True
        # Cover only the graphics viewport, not the whole console toplevel
        # (which includes the menu bar and tabs). Otherwise the container
        # looks like an independent chromeless window on top.
        gwin = self._viewport.get_window() if self._viewport else None
        if gwin is None:
            return True
        root = _ULONG()
        gx, gy = ctypes.c_int(), ctypes.c_int()
        cw, ch = ctypes.c_uint(), ctypes.c_uint()
        bw, depth = ctypes.c_uint(), ctypes.c_uint()
        with xerr_guard():
            if lib.XGetGeometry(xd, gwin.get_xid(), ctypes.byref(root),
                                ctypes.byref(gx), ctypes.byref(gy),
                                ctypes.byref(cw), ctypes.byref(ch),
                                ctypes.byref(bw), ctypes.byref(depth)):
                lib.XMoveWindow(xd, self._qemu_xid, gx.value, gy.value)
                lib.XResizeWindow(xd, self._qemu_xid, cw.value, ch.value)
                lib.XFlush(xd)
        return True

    def _check_window(self):
        if self._reparented:
            return False
        # The child is created at init and published as the property. Only
        # operate on that XID; never fall back to reparenting a standalone
        # window (that is what broke input).
        lib = _xlib()
        dpy = lib.XOpenDisplay(None)
        xid = self._read_embed_target(lib, dpy) if dpy else 0
        if dpy:
            lib.XCloseDisplay(dpy)
        if not xid:
            return True
        self._qemu_xid = xid
        if self._reparent_window():
            self._window_check_id = None
            self._geom_poll_id = GObject.timeout_add(500, self._poll_geometry)
            self.emit("connected")
            return False
        self._qemu_xid = None
        return True

    def _read_embed_target(self, lib, xd):
        atom = lib.XInternAtom(xd, b"_REIMS_EMBED_PARENT", True)
        if not atom:
            return 0
        rtype = _ULONG()
        rfmt = ctypes.c_int()
        n = _ULONG()
        after = _ULONG()
        data = _PTR()
        rc = lib.XGetWindowProperty(
            xd, lib.XDefaultRootWindow(xd), atom, 0, 4, 0, 0,
            ctypes.byref(rtype), ctypes.byref(rfmt), ctypes.byref(n),
            ctypes.byref(after), ctypes.byref(data))
        if rc != 0 or not data.value or n.value < 1:
            return 0
        try:
            return ctypes.c_ulong.from_address(data.value).value
        finally:
            lib.XFree(data)

    def _create_embed_target(self, lib, xd):
        """Create or reuse the plain X container that reims-vgpu embeds into.
        Returns the XID of the container, or 0 on failure.
        """
        atom = lib.XInternAtom(xd, b"_REIMS_EMBED_PARENT", True)
        if atom:
            # Try to reuse existing target
            target = self._read_embed_target(lib, xd)
            if target:
                # Verify it still exists
                attrs = _XSetWindowAttributes()
                lib.XGetWindowAttributes(xd, target, ctypes.byref(attrs))
                return target

        # Create a new one
        root = lib.XDefaultRootWindow(xd)
        container = lib.XCreateSimpleWindow(xd, lib.XDefaultRootWindow(xd), 0, 0, 1, 1, 0, 0, 0)
        if not container:
            return 0
        lib.XMapWindow(xd, container)

        atom = lib.XInternAtom(xd, b"_REIMS_EMBED_PARENT", False)
        xa_window = lib.XInternAtom(xd, b"WINDOW", False) or 20
        value = _ULONG(container)
        lib.XChangeProperty(xd, lib.XDefaultRootWindow(xd), atom,
                            xa_window, 32, 0, ctypes.byref(_ULONG(container)), 1)
        lib.XFlush(xd)
        return container

    def _reparent_window(self):
        """Raise the GTK-child so SDL's rendering is above the empty area."""
        if not self._qemu_xid:
            return False
        lib = _xlib()
        _prepare(lib)
        xd = _xdisplay(self._viewport.get_display()) if self._viewport else None
        if not xd:
            return False
        with xerr_guard():
            lib.XRaiseWindow(xd, self._qemu_xid)
            lib.XFlush(xd)
        self._reparented = True
        return True

    def _unreparent_window(self):
        if not self._reparented or not self._qemu_xid:
            return
        try:
            lib = _xlib()
            _prepare(lib)
            with xerr_guard():
                xd = (_xdisplay(self._viewport.get_display())
                      if self._viewport else None)
                if xd and _window_alive(lib, xd, self._qemu_xid):
                    # GTK child persists for the next boot: just hide it.
                    lib.XUnmapWindow(xd, self._qemu_xid)
                    lib.XFlush(xd)
        except Exception as e:
            log.error("Error releasing Reims window: %s", e)
        finally:
            self._reparented = False

    def _on_viewport_unrealize(self, viewport):
        ignore = viewport
        if self._reparented:
            self._unreparent_window()
            self._arm_window_check()
