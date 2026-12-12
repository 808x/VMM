/* SPDX-License-Identifier: GPL-2.0-or-later */

/*
 * Keyboard input profiles.
 *
 * The profile rewrites Linux keycodes before the HID keyboard queue converts
 * them to scancodes.  "macos" swaps Control and Command, and expands the
 * PrintScreen and Delete keys into the shortcuts macOS expects.
 */

#include "qemu/osdep.h"
#include "qemu/bitmap.h"
#include "qapi/error.h"
#include "hw/input/hid.h"
#include "hw/input/hid-kbd-profile.h"
#include "standard-headers/linux/input-event-codes.h"

enum {
    KBD_PROFILE_MACOS = 1,
};

typedef struct HIDKbdCombo {
    unsigned int key;
    bool hold;
    int n;
    unsigned int seq[4];
} HIDKbdCombo;

static const HIDKbdCombo macos_combos[] = {
    /* PrintScreen: Cmd+Shift+3, one tap per press. */
    { KEY_SYSRQ, false, 3, { KEY_LEFTMETA, KEY_LEFTSHIFT, KEY_3 } },
    { KEY_PRINT, false, 3, { KEY_LEFTMETA, KEY_LEFTSHIFT, KEY_3 } },
    /* Delete: Cmd+Backspace, held so the guest can repeat it. */
    { KEY_DELETE, true, 2, { KEY_LEFTMETA, KEY_BACKSPACE } },
};

struct HIDKbdProfile {
    int kind;
    DECLARE_BITMAP(held, KEY_CNT);
    DECLARE_BITMAP(swallowed, KEY_CNT);
    uint8_t syn_mask[KEY_CNT];
};

static void profile_emit(HIDState *hs, HIDKbdProfile *p,
                         unsigned int key, bool down)
{
    hid_keyboard_queue_key(hs, key, down);
    if (down) {
        set_bit(key, p->held);
    } else {
        clear_bit(key, p->held);
    }
}

static void combo_press(HIDState *hs, HIDKbdProfile *p,
                        const HIDKbdCombo *combo, unsigned int source)
{
    uint8_t mask = 0;
    int i;

    for (i = 0; i < combo->n; i++) {
        unsigned int key = combo->seq[i];

        if (test_bit(key, p->held)) {
            continue;
        }
        profile_emit(hs, p, key, true);
        mask |= (uint8_t)(1u << i);
    }

    if (!combo->hold) {
        for (i = combo->n - 1; i >= 0; i--) {
            if (mask & (1u << i)) {
                profile_emit(hs, p, combo->seq[i], false);
            }
        }
        mask = 0;
    }
    p->syn_mask[source] = mask;
}

static void combo_release(HIDState *hs, HIDKbdProfile *p,
                          const HIDKbdCombo *combo, unsigned int source)
{
    uint8_t mask = p->syn_mask[source];
    int i;

    for (i = combo->n - 1; i >= 0; i--) {
        if (mask & (1u << i)) {
            profile_emit(hs, p, combo->seq[i], false);
        }
    }
    p->syn_mask[source] = 0;
}

static bool macos_event(HIDState *hs, HIDKbdProfile *p,
                        unsigned int lnx, bool down)
{
    const HIDKbdCombo *combo = NULL;
    int i;

    switch (lnx) {
    case KEY_LEFTCTRL:
        profile_emit(hs, p, KEY_LEFTMETA, down);
        return true;
    case KEY_RIGHTCTRL:
        profile_emit(hs, p, KEY_RIGHTMETA, down);
        return true;
    case KEY_LEFTMETA:
        profile_emit(hs, p, KEY_LEFTCTRL, down);
        return true;
    case KEY_RIGHTMETA:
        profile_emit(hs, p, KEY_RIGHTCTRL, down);
        return true;
    default:
        break;
    }

    for (i = 0; i < ARRAY_SIZE(macos_combos); i++) {
        if (macos_combos[i].key == lnx) {
            combo = &macos_combos[i];
            break;
        }
    }

    if (combo) {
        if (down) {
            if (!test_bit(lnx, p->swallowed)) {
                set_bit(lnx, p->swallowed);
                combo_press(hs, p, combo, lnx);
            }
        } else if (test_bit(lnx, p->swallowed)) {
            clear_bit(lnx, p->swallowed);
            combo_release(hs, p, combo, lnx);
        }
        return true;
    }

    if (down) {
        set_bit(lnx, p->held);
    } else {
        clear_bit(lnx, p->held);
    }
    return false;
}

HIDKbdProfile *hid_kbd_profile_new(const char *name, Error **errp)
{
    HIDKbdProfile *p;

    if (g_strcmp0(name, "macos") != 0) {
        error_setg(errp, "Unsupported keyboard profile '%s'", name ?: "");
        return NULL;
    }

    p = g_new0(HIDKbdProfile, 1);
    p->kind = KBD_PROFILE_MACOS;
    return p;
}

void hid_kbd_profile_free(HIDKbdProfile *p)
{
    g_free(p);
}

void hid_kbd_profile_reset(HIDKbdProfile *p)
{
    if (!p) {
        return;
    }
    bitmap_zero(p->held, KEY_CNT);
    bitmap_zero(p->swallowed, KEY_CNT);
    memset(p->syn_mask, 0, sizeof(p->syn_mask));
}

bool hid_kbd_profile_event(HIDState *hs, unsigned int lnx, bool down)
{
    HIDKbdProfile *p = hs->kbd_profile;

    if (!p) {
        return false;
    }
    if (p->kind == KBD_PROFILE_MACOS) {
        return macos_event(hs, p, lnx, down);
    }
    return false;
}
