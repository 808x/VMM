/* SPDX-License-Identifier: GPL-2.0-or-later */

#ifndef QEMU_HID_KBD_PROFILE_H
#define QEMU_HID_KBD_PROFILE_H

#include "qapi/error.h"
#include "hw/input/hid.h"

typedef struct HIDKbdProfile HIDKbdProfile;

HIDKbdProfile *hid_kbd_profile_new(const char *name, Error **errp);
void hid_kbd_profile_free(HIDKbdProfile *profile);
void hid_kbd_profile_reset(HIDKbdProfile *profile);
bool hid_kbd_profile_event(HIDState *hs, unsigned int lnx, bool down);

#endif
