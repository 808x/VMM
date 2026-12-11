"""macOS keyboard profile support.

QEMU applies the physical key remap when usb-kbd has profile=macos.  Synthetic
Send Keys still go through the same HID keyboard, so the logical macOS combos
are translated back to the physical keys QEMU expects.
"""

import xml.etree.ElementTree as ET

import libvirt

from virtinst import log


LINUX_KEYCODES = {
    "Control_L": 29,
    "Control_R": 97,
    "Shift_L": 42,
    "Shift_R": 54,
    "Alt_L": 56,
    "Alt_R": 100,
    "Meta_L": 125,
    "Meta_R": 126,
    "BackSpace": 14,
    "Delete": 111,
    "Escape": 1,
    "Print": 99,
    "Power": 116,
    "Q": 16,
    "3": 4,
}
for _i in range(1, 11):
    LINUX_KEYCODES["F%d" % _i] = 58 + _i
LINUX_KEYCODES["F11"] = 87
LINUX_KEYCODES["F12"] = 88

# Logical macOS modifier -> physical key QEMU's macos profile maps from.
LOGICAL_TO_PHYSICAL = {
    "Meta_L": "Control_L",
    "Meta_R": "Control_R",
    "Control_L": "Meta_L",
    "Control_R": "Meta_R",
}

MENU_ITEMS = [
    ("Shift+Cmd+Q", ["Meta_L", "Shift_L", "Q"]),
    ("Cmd+Opt+Escape", ["Meta_L", "Alt_L", "Escape"]),
    ("Shift+Cmd+Opt+Escape", ["Meta_L", "Alt_L", "Shift_L", "Escape"]),
    (None, None),
]
MENU_ITEMS += [
    ("Ctrl+F%d" % i, ["Control_L", "F%d" % i]) for i in range(1, 13)
]
MENU_ITEMS += [
    (None, None),
    ("Print", ["Meta_L", "Shift_L", "3"]),
]


def _has_profile(xml, profile):
    try:
        root = ET.fromstring(xml)
    except ET.ParseError:
        return False
    token = "profile=%s" % profile
    for elem in root.iter():
        if not elem.tag.endswith("arg"):
            continue
        value = elem.get("value") or ""
        parts = value.split(",")
        if parts and parts[0] == "usb-kbd" and token in parts[1:]:
            return True
    return False


def is_macos(vm):
    if vm is None:
        return False
    try:
        xml = vm.get_backend().XMLDesc(0)
    except Exception:
        return False
    return _has_profile(xml, "macos")


def translate(keys):
    return [LOGICAL_TO_PHYSICAL.get(key, key) for key in keys]


def send(vm, keys):
    """Send a logical macOS combo through libvirt's Linux keycode interface."""
    if vm is None:
        return False
    try:
        codes = [LINUX_KEYCODES[key] for key in translate(keys)]
    except KeyError as e:
        log.warning("macOS key send: no keycode for %s", e)
        return False
    try:
        dom = vm.get_backend()
        dom.sendKey(libvirt.VIR_KEYCODE_SET_LINUX, 100, codes, len(codes), 0)
    except Exception as e:
        log.warning("macOS key send failed: %s", e)
        return False
    return True
