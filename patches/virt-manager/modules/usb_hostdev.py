#
# Copyright 2026
#
# This work is licensed under the GNU GPLv2 or later.
# See the COPYING file in the top-level directory.
"""libvirt hostdev USB manager for the spice-shaped USB menu.

The reims macOS guest cannot carry SPICE graphics (it stalls the boot),
so the usb-menu's spice USB manager is unavailable.  This module presents
the same device/manager interface backed by libvirt node devices and
<hostdev type='usb'> attachments, so usb_redirect.py and the menu need
no changes.

Reims-ctl does the same thing with QMP `device_add usb-host`; libvirt's
native equivalent is attachDevice() with a managed USB hostdev.
"""

import os
import xml.etree.ElementTree as ET

from gi.repository import GLib
from gi.repository import GObject

from virtinst import log


def _vendor_product(xml):
    root = ET.fromstring(xml)
    cap = root.find("capability[@type='usb_device']")
    if cap is None:
        return None
    vendor = cap.find("vendor")
    product = cap.find("product")
    if vendor is None or product is None:
        return None
    vid = (vendor.get("id") or "").lower().replace("0x", "")
    pid = (product.get("id") or "").lower().replace("0x", "")
    if len(vid) != 4 or len(pid) != 4:
        return None
    return vid, pid, (vendor.text or "").strip(), (product.text or "").strip()


class UsbHostdevDevice(GObject.GObject):
    """One host USB device, shaped like spice-gtk's UsbDevice."""

    def __init__(self, name, vid, pid, vendor_text, product_text, busnum, devnum):
        GObject.GObject.__init__(self)
        self.name = name
        self.vid = vid
        self.pid = pid
        self.busnum = busnum
        self.devnum = devnum
        vendor_text = vendor_text or ("Vendor %s" % vid.upper())
        product_text = product_text or ("Device %s" % pid.upper())
        self.description = "%s %s [%s:%s] at %s-%s" % (
            vendor_text, product_text, vid, pid, busnum, devnum)

    def get_description(self):
        return self.description

    def __hash__(self):
        return hash((self.name, self.vid, self.pid, self.busnum, self.devnum))

    def __eq__(self, other):
        return (isinstance(other, UsbHostdevDevice)
                and self.name == other.name
                and self.vid == other.vid
                and self.pid == other.pid)


def _hostdev_xml(device):
    return (
        "<hostdev mode='subsystem' type='usb' managed='yes'>\n"
        "  <source>\n"
        "    <vendor id='0x%s'/>\n"
        "    <product id='0x%s'/>\n"
        "  </source>\n"
        "</hostdev>\n" % (device.vid, device.pid))


class UsbHostdevManager(GObject.GObject):
    """Spice-shaped manager backed by libvirt hostdev attach/detach."""

    __gsignals__ = {
        "device-added": (GObject.SignalFlags.RUN_FIRST, None, (object,)),
        "device-removed": (GObject.SignalFlags.RUN_FIRST, None, (object,)),
    }

    def __init__(self, vm):
        GObject.GObject.__init__(self)
        self._vm = vm
        self._devices = {}
        self._poll_id = GLib.timeout_add(2000, self._poll)
        self._refresh()

    def cleanup(self):
        if self._poll_id:
            GLib.source_remove(self._poll_id)
            self._poll_id = None

    ################################
    # Device enumeration
    ################################

    def _poll(self):
        try:
            self._refresh()
        except Exception as e:  # pragma: no cover
            log.debug("USB hostdev refresh failed: %s", e)
        return True

    def _refresh(self):
        conn = self._vm.conn.get_backend()
        found = {}
        try:
            for dev in conn.listAllDevices(0):
                try:
                    xml = dev.XMLDesc(0)
                    parsed = _vendor_product(xml)
                    if parsed is None:
                        continue
                    vid, pid, vendor_text, product_text = parsed
                    root = ET.fromstring(xml)
                    # reims-ctl skips hubs (USB class 09); attaching one
                    # would take the host's ports down with it.
                    syspath = root.findtext("path")
                    if syspath:
                        try:
                            with open(os.path.join(syspath, "bDeviceClass")) as f:
                                if f.read().strip() == "09":
                                    continue
                        except OSError:
                            pass
                    cap = root.find("capability[@type='usb_device']")
                    busnum = (cap.findtext("bus") or "0").strip()
                    devnum = (cap.findtext("device") or "0").strip()
                    name = root.findtext("name") or "%s.%s" % (busnum, devnum)
                    obj = UsbHostdevDevice(name, vid, pid, vendor_text,
                                           product_text, busnum, devnum)
                    found[hash(obj)] = obj
                except Exception:  # pragma: no cover
                    continue
        except Exception as e:  # pragma: no cover
            log.debug("USB hostdev enumeration failed: %s", e)
            return

        for key, obj in found.items():
            if key not in self._devices:
                self.emit("device-added", obj)
        for key, obj in list(self._devices.items()):
            if key not in found:
                self.emit("device-removed", obj)
        self._devices = found

    def get_devices(self):
        return list(self._devices.values())

    def vmm_seed_usb_cache(self, cache):
        """Fill a freshly installed cache with devices found at startup."""
        for device in self.get_devices():
            cache._devices[hash(device)] = device

    def is_device_shared_cd(self, device):
        return False

    ################################
    # Attached state
    ################################

    def _attached_ids(self):
        attached = set()
        try:
            root = ET.fromstring(self._vm.get_backend().XMLDesc(0))
            for hostdev in root.iter("hostdev"):
                if hostdev.get("type") != "usb":
                    continue
                source = hostdev.find("source")
                if source is None:
                    continue
                vendor = source.find("vendor")
                product = source.find("product")
                if vendor is None or product is None:
                    continue
                vid = (vendor.get("id") or "").lower().replace("0x", "")
                pid = (product.get("id") or "").lower().replace("0x", "")
                attached.add((vid, pid))
        except Exception as e:  # pragma: no cover
            log.debug("USB hostdev state read failed: %s", e)
        return attached

    def is_device_connected(self, device):
        return (device.vid, device.pid) in self._attached_ids()

    ################################
    # spice-shaped async API
    ################################

    def connect_device_async(self, device, cancellable, callback, data):
        def _work():
            result = True
            try:
                self._vm.get_backend().attachDevice(_hostdev_xml(device))
            except Exception as e:  # pragma: no cover
                result = e
            callback(self, result, data)
            return False
        GLib.idle_add(_work)

    def disconnect_device_async(self, device, cancellable, callback, data):
        def _work():
            result = True
            try:
                backend = self._vm.get_backend()
                xml = backend.XMLDesc(0)
                root = ET.fromstring(xml)
                for hostdev in list(root.iter("hostdev")):
                    if hostdev.get("type") != "usb":
                        continue
                    source = hostdev.find("source")
                    if source is None:
                        continue
                    vendor = source.find("vendor")
                    product = source.find("product")
                    if vendor is None or product is None:
                        continue
                    vid = (vendor.get("id") or "").lower().replace("0x", "")
                    pid = (product.get("id") or "").lower().replace("0x", "")
                    if (vid, pid) != (device.vid, device.pid):
                        continue
                    backend.detachDevice(ET.tostring(hostdev, encoding="unicode"))
                    break
            except Exception as e:  # pragma: no cover
                result = e
            callback(self, result, data)
            return False
        GLib.idle_add(_work)

    def connect_device_finish(self, result):
        if isinstance(result, Exception):
            raise result
        return result

    def disconnect_device_finish(self, result):
        if isinstance(result, Exception):
            raise result
        return result
