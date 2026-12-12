/* Native Linux evdev source for PTP and Apple serializers. */

#include "qemu/osdep.h"
#include <math.h>
#include "qapi/error.h"
#include "qemu/main-loop.h"
#include "hw/input/hid-trackpad.h"

#ifdef CONFIG_LINUX

#include <linux/input.h>
#include <sys/ioctl.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>

#ifndef MT_TOOL_PALM
#define MT_TOOL_PALM 2
#endif

struct HIDTrackpadEvdev {
    int fd;
    bool grab;
    bool single;
    bool softclip;
    bool session;
    int x_min, x_max;
    int y_min, y_max;
    int cur_slot;
    bool sync_drop;
    /* Virtual sensor: gained positions. 1F/2F 1:1; 3F+ gain3 (Apple)
     * or gain3p (PTP). */
    int gain3;
    int gain3p;
    /* Ramped gains: count changes (finger flap at pad edges) would
     * otherwise step the gain instantly, kicking gesture velocity
     * spikes that hosts read as flicks. */
    int gain_cur_x;
    int gain_cur_y;
    int count_peak;
    int count_hold;
    int rem_x, rem_y;
    int prev_cx, prev_cy;
    int cvirt_x, cvirt_y;
    bool cinit[2]; /* per-axis centroid init */
    bool in_gesture;
    int lift_grace;
    int lift_hold[HID_TRACKPAD_SLOTS];
    int64_t lift_us[HID_TRACKPAD_SLOTS]; /* when the lift was held */
    int held_ref_x, held_ref_y;          /* live centroid at the last frame */
    bool held_ref_valid;
    int raw_x[HID_TRACKPAD_SLOTS];
    int raw_y[HID_TRACKPAD_SLOTS];
    /* Unclamped virtual positions (gain accumulated); slot->x/y hold
     * the soft-clipped reports derived from these. */
    int virt_x[HID_TRACKPAD_SLOTS];
    int virt_y[HID_TRACKPAD_SLOTS];
    /* Shared soft-clip anchor per axis (centroid at second landing). */
    int canchor_x, canchor_y;
    bool canchor_x_valid, canchor_y_valid;
    bool have_raw_x[HID_TRACKPAD_SLOTS];
    bool have_raw_y[HID_TRACKPAD_SLOTS];
};

static bool evdev_abs_range(int fd, int code, int *lo, int *hi, int *res)
{
    struct input_absinfo ai;

    if (ioctl(fd, EVIOCGABS(code), &ai) < 0) {
        return false;
    }
    *lo = ai.minimum;
    *hi = ai.maximum;
    if (res) {
        *res = ai.resolution;
    }
    return *hi > *lo;
}

static int evdev_abs_value(int fd, int code)
{
    struct input_absinfo ai;

    return ioctl(fd, EVIOCGABS(code), &ai) < 0 ? -1 : ai.value;
}

static bool evdev_mt_slots(int fd, int code, int *out, int n)
{
    uint8_t buf[4 + sizeof(int) * HID_TRACKPAD_SLOTS];
    int *v = (int *)(buf + 4);
    int i;

    *(uint32_t *)buf = code;
    if (ioctl(fd, EVIOCGMTSLOTS(4 + n * sizeof(int)), buf) < 0) {
        return false;
    }
    for (i = 0; i < n; i++) {
        out[i] = v[i];
    }
    return true;
}

static int evdev_map(int value, int lo, int hi, int out_hi)
{
    if (hi <= lo) {
        return 0;
    }
    value = MAX(lo, MIN(value, hi));
    return (int)((((int64_t)value - lo) * out_hi) / (hi - lo));
}

static void evdev_reset_slots(HIDState *hs)
{
    HIDTrackpadState *tp = hs->tp;
    int i;

    if (tp->evdev) {
        memset(tp->evdev->lift_hold, 0, sizeof(tp->evdev->lift_hold));
        memset(tp->evdev->have_raw_x, 0, sizeof(tp->evdev->have_raw_x));
        memset(tp->evdev->have_raw_y, 0, sizeof(tp->evdev->have_raw_y));
    }
    for (i = 0; i < HID_TRACKPAD_SLOTS; i++) {
        tp->slot[i].active = false;
        tp->slot[i].just_lifted = false;
        tp->slot[i].tool_type = 0;
    }
    tp->pending = true;
}

static int evdev_active_slots(HIDTrackpadState *tp)
{
    int i, n = 0;

    for (i = 0; i < HID_TRACKPAD_SLOTS; i++) {
        if (tp->slot[i].active && !tp->slot[i].just_lifted) {
            n++;
        }
    }
    return n;
}

/* Exponential approach to the edge from an anchor; slope 1 at anchor. */
static int evdev_softclip(int u, int anchor)
{
    const int r = 0x7fff;

    if (u >= anchor) {
        if (anchor >= r) {
            return r;
        }
        return r - (int)((r - anchor) *
                         exp(-(double)(u - anchor) / (r - anchor)));
    }
    if (anchor <= 0) {
        return 0;
    }
    return (int)(anchor * exp(-(double)(anchor - u) / anchor));
}

/* Record one raw axis sample; the frame-level update applies gain to the
 * centroid so pinch/spread separation stays 1:1. */
static void evdev_apply_axis(HIDTrackpadEvdev *e, HIDTrackpadState *tp,
                             int idx, bool is_x, int raw)
{
    int *prev = is_x ? &e->raw_x[idx] : &e->raw_y[idx];
    int *virt = is_x ? &e->virt_x[idx] : &e->virt_y[idx];
    bool *have = is_x ? &e->have_raw_x[idx] : &e->have_raw_y[idx];
    int nactive = evdev_active_slots(tp);

    if (!*have) {
        *prev = raw;
        *have = true;
        *virt = raw;
    } else {
        int d = raw - *prev;

        /* Boot-mouse fallback (before the guest enables MT) follows slot 0. */
        if (idx == 0) {
            if (is_x) {
                tp->fallback_dx += d;
            } else {
                tp->fallback_dy += d;
            }
        }
        *prev = raw;
    }
    {
        bool *cvalid = is_x ? &e->canchor_x_valid : &e->canchor_y_valid;
        int *canchor = is_x ? &e->canchor_x : &e->canchor_y;

        if (nactive == 0) {
            *cvalid = false;
        } else if (!*cvalid) {
            long sum = 0;
            int cnt = 0, i;

            for (i = 0; i < HID_TRACKPAD_SLOTS; i++) {
                bool have_i = is_x ? e->have_raw_x[i] : e->have_raw_y[i];

                if (!tp->slot[i].active || tp->slot[i].just_lifted ||
                    !have_i) {
                    continue;
                }
                sum += is_x ? e->raw_x[i] : e->raw_y[i];
                cnt++;
            }
            if (cnt > 0) {
                *canchor = (int)(sum / cnt);
                *cvalid = true;
            }
        }
    }
}

/* Gain the gesture centroid, then add each contact's raw offset back so
 * pinch/spread separation is never amplified (a 4F pinch would otherwise
 * cross the centroid and read as a spread). */
static void evdev_update_virtual(HIDState *hs)
{
    HIDTrackpadState *tp = hs->tp;
    HIDTrackpadEvdev *e = tp->evdev;
    int nactive = evdev_active_slots(tp);
    int ntarget = MAX(nactive, e->count_peak);
    int target = ntarget >= 3 ? (tp->apple_mode ? e->gain3 : e->gain3p) : 100;
    static int ramp_div = -1;
    int axis;

    if (ramp_div < 0) {
        const char *v = g_getenv("VMM_TOUCH_GAIN_RAMP");
        ramp_div = v ? MAX(1, MIN(8, atoi(v))) : 2;
    }
    if (nactive == 0) {
        e->cinit[0] = e->cinit[1] = false;
        e->prev_cx = e->prev_cy = 0;
        e->cvirt_x = e->cvirt_y = 0;
        e->rem_x = e->rem_y = 0;
        e->gain_cur_x = e->gain_cur_y = 100;
        return;
    }
    for (axis = 0; axis < 2; axis++) {
        bool is_x = axis == 0;
        int *raw = is_x ? e->raw_x : e->raw_y;
        int *virt = is_x ? e->virt_x : e->virt_y;
        bool *have = is_x ? e->have_raw_x : e->have_raw_y;
        int *cur = is_x ? &e->gain_cur_x : &e->gain_cur_y;
        int *rem = is_x ? &e->rem_x : &e->rem_y;
        int *prev_c = is_x ? &e->prev_cx : &e->prev_cy;
        int *cvirt = is_x ? &e->cvirt_x : &e->cvirt_y;
        long sum = 0;
        int cnt = 0, i, c, delta, step;

        for (i = 0; i < HID_TRACKPAD_SLOTS; i++) {
            if (tp->slot[i].active && !tp->slot[i].just_lifted && have[i]) {
                sum += raw[i];
                cnt++;
            }
        }
        if (cnt == 0) {
            continue;
        }
        c = (int)(sum / cnt);
        if (!e->cinit[axis] || target > *cur) {
            *cur = target;
        } else {
            int diff = target - *cur;

            if (diff < -3) {
                int st = diff / ramp_div;

                *cur += st ? st : -1;
            } else {
                *cur = target;
            }
        }
        if (!e->cinit[axis]) {
            *prev_c = c;
            *cvirt = c;
        }
        delta = c - *prev_c;
        {
            int64_t num = (int64_t)delta * *cur + *rem;

            step = (int)(num / 100);
            *rem = (int)(num % 100);
        }
        *cvirt += step;
        *prev_c = c;
        for (i = 0; i < HID_TRACKPAD_SLOTS; i++) {
            if (!(tp->slot[i].active && !tp->slot[i].just_lifted && have[i])) {
                continue;
            }
            virt[i] = raw[i] + (*cvirt - c);
            if (is_x) {
                tp->slot[i].x = MAX(0, MIN(0x7fff, virt[i]));
            } else {
                tp->slot[i].y = MAX(0, MIN(0x7fff, virt[i]));
            }
        }
        e->cinit[axis] = true;
    }
}

/* Expire held lifts; true if one tipped off.  Time based: the keep-alive
 * can be postponed indefinitely by a pad that reports faster than 8 ms. */
bool hid_trackpad_evdev_expire_lifts(HIDState *hs)
{
    HIDTrackpadState *tp = hs && hs->tp ? hs->tp : NULL;
    HIDTrackpadEvdev *e = tp ? tp->evdev : NULL;
    bool expired = false;
    int64_t now;
    int i;

    if (!e) {
        return false;
    }
    now = qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL) / 1000;
    for (i = 0; i < HID_TRACKPAD_SLOTS; i++) {
        if (e->lift_hold[i] > 0 &&
            now - e->lift_us[i] >= (int64_t)e->lift_grace * 8000) {
            e->lift_hold[i] = 0;
            if (tp->slot[i].active && !tp->slot[i].just_lifted) {
                tp->slot[i].just_lifted = true;
                tp->pending = true;
                expired = true;
            }
        }
    }
    return expired;
}

/* Clip the gesture centroid, then add each contact's offset back so
 * pinch/spread separation is preserved. */
static void evdev_apply_centroid_clip(HIDState *hs)
{
    HIDTrackpadState *tp = hs->tp;
    HIDTrackpadEvdev *e = tp->evdev;
    int nactive = evdev_active_slots(tp);
    int ntarget = MAX(nactive, e->count_peak);
    int axis;

    if (!e->softclip || ntarget < 3) {
        return;
    }
    for (axis = 0; axis < 2; axis++) {
        bool is_x = axis == 0;
        int *virt = is_x ? e->virt_x : e->virt_y;
        bool *have = is_x ? e->have_raw_x : e->have_raw_y;
        int anchor_v = is_x
                       ? (e->canchor_x_valid ? e->canchor_x : 0)
                       : (e->canchor_y_valid ? e->canchor_y : 0);
        long sum = 0;
        int cnt = 0, i, c, c_clip;

        for (i = 0; i < HID_TRACKPAD_SLOTS; i++) {
            if (tp->slot[i].active && !tp->slot[i].just_lifted && have[i]) {
                sum += virt[i];
                cnt++;
            }
        }
        if (cnt == 0) {
            continue;
        }
        c = (int)(sum / cnt);
        if ((is_x && !e->canchor_x_valid) ||
            (!is_x && !e->canchor_y_valid)) {
            anchor_v = c;
        }
        c_clip = evdev_softclip(c, anchor_v);
        for (i = 0; i < HID_TRACKPAD_SLOTS; i++) {
            int *vpos = is_x ? &tp->slot[i].x : &tp->slot[i].y;

            if (!(tp->slot[i].active && !tp->slot[i].just_lifted &&
                  have[i])) {
                continue;
            }
            *vpos = MAX(0, MIN(0x7fff, c_clip + (virt[i] - c)));
        }
    }
}

static void evdev_sync(HIDState *hs)
{
    HIDTrackpadState *tp = hs->tp;
    HIDTrackpadEvdev *e = tp->evdev;
    static int hold_frames = -1;
    int active;

    /* Frames arriving faster than the keep-alive must still expire holds. */
    hid_trackpad_evdev_expire_lifts(hs);
    active = evdev_active_slots(tp);
    if (hold_frames < 0) {
        const char *v = g_getenv("VMM_TOUCH_COUNT_HOLD");
        hold_frames = v ? MAX(0, atoi(v)) : 12;
    }
    if (active >= e->count_peak) {
        e->count_peak = active;
        e->count_hold = hold_frames;
    } else if (e->count_hold > 0) {
        e->count_hold--;
    } else {
        e->count_peak = active;
    }
    if (active == 0) {
        e->count_peak = 0;
        e->count_hold = 0;
    }

    /* Final lift: nothing live remains outside the grace holds, so tip
     * off now. Two extra frames of zero velocity starve the gesture
     * commit and cause the snap-back. */
    {
        int live = 0, i;

        for (i = 0; i < HID_TRACKPAD_SLOTS; i++) {
            if (tp->slot[i].active && !tp->slot[i].just_lifted &&
                e->lift_hold[i] == 0) {
                live++;
            }
        }
        if (live == 0) {
            for (i = 0; i < HID_TRACKPAD_SLOTS; i++) {
                if (e->lift_hold[i] > 0) {
                    e->lift_hold[i] = 0;
                    if (tp->slot[i].active && !tp->slot[i].just_lifted) {
                        tp->slot[i].just_lifted = true;
                        tp->pending = true;
                    }
                }
            }
        }
    }

    /* Gesture over: once fewer than two contacts remain live, drop every
     * carried gain/anchor/latch so the next gesture cannot be blocked or
     * mis-oriented by the previous one. */
    {
        int live = 0, i;

        for (i = 0; i < HID_TRACKPAD_SLOTS; i++) {
            if (tp->slot[i].active && !tp->slot[i].just_lifted) {
                live++;
            }
        }
        if (live >= 2) {
            e->in_gesture = true;
        } else if (e->in_gesture) {
            e->in_gesture = false;
            e->count_peak = 0;
            e->count_hold = 0;
            e->gain_cur_x = e->gain_cur_y = 100;
            e->rem_x = e->rem_y = 0;
            e->cinit[0] = e->cinit[1] = false;
            e->prev_cx = e->prev_cy = 0;
            e->cvirt_x = e->cvirt_y = 0;
            e->canchor_x_valid = e->canchor_y_valid = false;
            tp->apple_y_3plus = false;
        }
    }

    /* A held flap is a ghost contact.  Translate it with the live
     * centroid so the separation does not jump and read as a pinch;
     * libinput ignores this, the macOS recognizer does not. */
    {
        int live = 0, held = 0, i, lcx = 0, lcy = 0;

        for (i = 0; i < HID_TRACKPAD_SLOTS; i++) {
            if (tp->slot[i].active && !tp->slot[i].just_lifted) {
                if (e->lift_hold[i] == 0 &&
                    e->have_raw_x[i] && e->have_raw_y[i]) {
                    lcx += e->raw_x[i];
                    lcy += e->raw_y[i];
                    live++;
                } else if (e->lift_hold[i] > 0) {
                    held++;
                }
            }
        }
        if (live > 0 && held > 0) {
            lcx /= live;
            lcy /= live;
            if (e->held_ref_valid) {
                int dx = lcx - e->held_ref_x;
                int dy = lcy - e->held_ref_y;

                for (i = 0; i < HID_TRACKPAD_SLOTS; i++) {
                    if (tp->slot[i].active && !tp->slot[i].just_lifted &&
                        e->lift_hold[i] > 0) {
                        e->raw_x[i] = MAX(0, MIN(0x7fff, e->raw_x[i] + dx));
                        e->raw_y[i] = MAX(0, MIN(0x7fff, e->raw_y[i] + dy));
                    }
                }
            }
            e->held_ref_x = lcx;
            e->held_ref_y = lcy;
            e->held_ref_valid = true;
        } else {
            e->held_ref_valid = false;
        }
    }

    evdev_update_virtual(hs);
    evdev_apply_centroid_clip(hs);

    if (e->single) {
        hid_trackpad_commit(hs);
        return;
    }
    if (active >= 2) {
        e->session = true;
        hid_trackpad_commit(hs);
        return;
    }
    if (active == 0 && e->session) {
        e->session = false;
        hid_trackpad_commit(hs);   /* final clear for the gesture */
        return;
    }
    if (!e->session) {
        /* Keep the guest pointer on the usb-tablet until a gesture starts. */
        tp->pending = false;
        hid_trackpad_retire_lifted(tp);
        return;
    }
    hid_trackpad_commit(hs);       /* report the remaining finger */
}

/* Rebuild state after SYN_DROPPED: query the kernel's current MT state. */
static void evdev_resync(HIDState *hs)
{
    HIDTrackpadState *tp = hs->tp;
    HIDTrackpadEvdev *e = tp->evdev;
    int ids[HID_TRACKPAD_SLOTS], xs[HID_TRACKPAD_SLOTS];
    int ys[HID_TRACKPAD_SLOTS], tools[HID_TRACKPAD_SLOTS] = { 0 };
    uint8_t keys[(BTN_LEFT / 8) + 1];
    int i;

    if (!e) {
        return;
    }
    e->cur_slot = evdev_abs_value(e->fd, ABS_MT_SLOT);
    if (e->cur_slot < 0 || e->cur_slot >= HID_TRACKPAD_SLOTS) {
        e->cur_slot = 0;
    }
    if (!evdev_mt_slots(e->fd, ABS_MT_TRACKING_ID, ids, HID_TRACKPAD_SLOTS) ||
        !evdev_mt_slots(e->fd, ABS_MT_POSITION_X, xs, HID_TRACKPAD_SLOTS) ||
        !evdev_mt_slots(e->fd, ABS_MT_POSITION_Y, ys, HID_TRACKPAD_SLOTS)) {
        return;
    }
    evdev_mt_slots(e->fd, ABS_MT_TOOL_TYPE, tools, HID_TRACKPAD_SLOTS);
    e->count_peak = e->count_hold = 0;
    memset(e->lift_hold, 0, sizeof(e->lift_hold));
    e->gain_cur_x = e->gain_cur_y = 100;
    e->cinit[0] = e->cinit[1] = false;
    e->in_gesture = false;
    e->prev_cx = e->prev_cy = 0;
    e->cvirt_x = e->cvirt_y = 0;
    e->canchor_x_valid = e->canchor_y_valid = false;
    e->session = false;
    e->rem_x = e->rem_y = 0;
    e->held_ref_valid = false;
    tp->frame_us = 0;
    for (i = 0; i < HID_TRACKPAD_SLOTS; i++) {
        HIDTrackpadSlot *sl = &tp->slot[i];
        int rx = evdev_map(xs[i], e->x_min, e->x_max, 0x7fff);
        int ry = evdev_map(ys[i], e->y_min, e->y_max, 0x7fff);

        sl->active = ids[i] >= 0;
        sl->just_lifted = false;
        sl->tool_type = sl->active && tools[i] == MT_TOOL_PALM ? 2 : 1;
        sl->apple_last_valid = false;
        sl->ptp_valid = false;
        sl->x = sl->active ? rx : 0;
        sl->y = sl->active ? ry : 0;
        e->have_raw_x[i] = e->have_raw_y[i] = sl->active;
        e->raw_x[i] = e->virt_x[i] = rx;
        e->raw_y[i] = e->virt_y[i] = ry;
    }
    if (ioctl(e->fd, EVIOCGKEY(sizeof(keys)), keys) >= 0) {
        tp->button_left = (keys[BTN_LEFT / 8] >> (BTN_LEFT % 8)) & 1;
    }
    tp->pending = true;
}

static void hid_trackpad_evdev_read(void *opaque)
{
    HIDState *hs = opaque;
    HIDTrackpadState *tp = hs->tp;
    HIDTrackpadEvdev *e = tp ? tp->evdev : NULL;
    struct input_event ev[64];
    ssize_t n;
    int i, count;

    if (!e) {
        return;
    }
    n = read(e->fd, ev, sizeof(ev));
    if (n < 0) {
        if (errno == EAGAIN || errno == EINTR) {
            return;
        }
        hid_trackpad_evdev_close(hs);      /* unplugged or revoked */
        return;
    }
    if (n == 0) {
        hid_trackpad_evdev_close(hs);
        return;
    }
    count = n / sizeof(ev[0]);
    for (i = 0; i < count; i++) {
        HIDTrackpadSlot *slot = NULL;

        if (e->sync_drop) {
            if (ev[i].type == EV_SYN && ev[i].code == SYN_REPORT) {
                e->sync_drop = false;
                evdev_resync(hs);
                evdev_sync(hs);
            }
            continue;
        }
        if (e->cur_slot >= 0 && e->cur_slot < HID_TRACKPAD_SLOTS) {
            slot = &tp->slot[e->cur_slot];
        }

        switch (ev[i].type) {
        case EV_ABS:
            switch (ev[i].code) {
            case ABS_MT_SLOT:
                e->cur_slot = -1;
                if (ev[i].value >= 0 && ev[i].value < HID_TRACKPAD_SLOTS) {
                    e->cur_slot = ev[i].value;
                }
                break;
            case ABS_MT_TRACKING_ID:
                if (!slot) {
                    break;
                }
                if (ev[i].value >= 0) {
                    int j, live = 0;

                    for (j = 0; j < HID_TRACKPAD_SLOTS; j++) {
                        if (tp->slot[j].active && !tp->slot[j].just_lifted) {
                            live++;
                        }
                    }
                    if (live == 0) {
                        /* Fresh gesture: do not inherit the previous
                         * gesture's gain peak, remainder or clip anchor.
                         * Quick-succession 2F spread needs this. */
                        e->count_peak = 0;
                        e->count_hold = 0;
                        e->gain_cur_x = e->gain_cur_y = 100;
                        e->rem_x = e->rem_y = 0;
                        e->cinit[0] = e->cinit[1] = false;
                        e->in_gesture = false;
                        e->prev_cx = e->prev_cy = 0;
                        e->cvirt_x = e->cvirt_y = 0;
                        e->canchor_x_valid = e->canchor_y_valid = false;
                        tp->apple_y_3plus = false;
                        e->held_ref_valid = false;
                    }
                    /* A fresh landing must not wait behind the previous
                     * gesture's queued post-lift frames. */
                    hid_trackpad_apple_abort_postlift(tp);
                    if (!slot->active || slot->just_lifted) {
                        slot->tool_type = 0;
                        /* fresh touchdown: re-anchor virtual position
                         * and restart the Apple Start lifecycle */
                        slot->apple_last_valid = false;
                        e->have_raw_x[e->cur_slot] = false;
                        e->have_raw_y[e->cur_slot] = false;
                    }
                    /* A landing replaces a held lift, so a flap keeps the
                     * count stable instead of becoming a new contact. */
                    e->lift_hold[e->cur_slot] = 0;
                    if (e->lift_grace > 0) {
                        for (j = 0; j < HID_TRACKPAD_SLOTS; j++) {
                            if (j != e->cur_slot && e->lift_hold[j] > 0 &&
                                tp->slot[j].active &&
                                !tp->slot[j].just_lifted) {
                                e->lift_hold[j] = 0;
                                tp->slot[j].just_lifted = true;
                            }
                        }
                    }
                    slot->active = true;
                    slot->just_lifted = false;
                    tp->pending = true;
                } else if (slot->active && !slot->just_lifted) {
                    /* Hold the lift briefly so 1-2 frame flaps never
                     * reach the guest recognizer.  Single mode never
                     * sets session; evdev_sync still tips off a final
                     * lift immediately. */
                    if (e->lift_grace > 0) {
                        e->lift_hold[e->cur_slot] = e->lift_grace;
                        e->lift_us[e->cur_slot] =
                            qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL) / 1000;
                        e->held_ref_valid = false;
                    } else {
                        slot->just_lifted = true;
                    }
                    tp->pending = true;
                }
                break;
            case ABS_MT_POSITION_X:
                if (!slot) {
                    break;
                }
                evdev_apply_axis(e, tp, e->cur_slot, true,
                                 evdev_map(ev[i].value, e->x_min, e->x_max,
                                           0x7fff));
                tp->pending = true;
                break;
            case ABS_MT_POSITION_Y:
                if (!slot) {
                    break;
                }
                evdev_apply_axis(e, tp, e->cur_slot, false,
                                 evdev_map(ev[i].value, e->y_min, e->y_max,
                                           0x7fff));
                tp->pending = true;
                break;
            case ABS_MT_TOOL_TYPE:
                if (!slot) {
                    break;
                }
                slot->tool_type = ev[i].value == MT_TOOL_PALM ? 2 : 1;
                tp->pending = true;
                break;
            default:
                break;
            }
            break;
        case EV_KEY:
            if (ev[i].code == BTN_LEFT) {
                tp->button_left = ev[i].value != 0;
                tp->pending = true;
            }
            break;
        case EV_SYN:
            if (ev[i].code == SYN_REPORT) {
                tp->frame_us = (int64_t)ev[i].input_event_sec * 1000000 +
                               ev[i].input_event_usec;
                evdev_sync(hs);
            } else if (ev[i].code == SYN_DROPPED) {
                e->sync_drop = true;
            }
            break;
        default:
            break;
        }
    }
}

int hid_trackpad_evdev_open(HIDState *hs, const char *path, bool grab,
                            Error **errp)
{
    HIDTrackpadState *tp = hs->tp;
    HIDTrackpadEvdev *e;
    struct input_event ev[64];
    const char *single = g_getenv("VMM_TOUCH_SINGLE");
    const char *softclip = g_getenv("VMM_TOUCH_SOFTCLIP");
    const char *gain3 = g_getenv("VMM_TOUCH_GAIN3");
    const char *gain3p = g_getenv("VMM_TOUCH_GAIN3_PTP");
    const char *lift_grace = g_getenv("VMM_TOUCH_LIFT_GRACE_FRAMES");
    int fd, xres = 0, yres = 0;

    if (!tp) {
        error_setg(errp, "trackpad evdev: device is not initialized");
        return -1;
    }
    if (tp->evdev) {
        error_setg(errp, "trackpad evdev: device already open");
        return -1;
    }
    fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) {
        error_setg_errno(errp, errno, "trackpad evdev: cannot open %s", path);
        return -1;
    }
    e = g_new0(HIDTrackpadEvdev, 1);
    e->fd = fd;
    {
        int clk = CLOCK_MONOTONIC;

        ioctl(fd, EVIOCSCLOCKID, &clk);
    }
    e->grab = grab;
    /* Apple's pad is the sole pointer; PTP keeps the tablet unless grabbed. */
    e->single = single ? atoi(single) != 0 : (grab || tp->apple_mode);
    /* Apple clamps the centroid; PTP keeps the exponential soft clip. */
    e->softclip = softclip ? atoi(softclip) != 0 : !tp->apple_mode;
    /* Percent gain for 3+ finger motion; default 2.50x, minimum 1.00x. */
    e->gain3 = gain3 ? MAX(100, atoi(gain3)) : 250;
    e->lift_grace = lift_grace ? MAX(0, atoi(lift_grace)) : 2;
    /* Percent gain for 3+ finger PTP motion; default 2.20x. */
    e->gain3p = gain3p ? MAX(100, atoi(gain3p)) : 220;
    e->cur_slot = evdev_abs_value(fd, ABS_MT_SLOT);
    if (e->cur_slot < 0 || e->cur_slot >= HID_TRACKPAD_SLOTS) {
        e->cur_slot = 0;
    }
    if (!evdev_abs_range(fd, ABS_MT_POSITION_X, &e->x_min, &e->x_max,
                         &xres) ||
        !evdev_abs_range(fd, ABS_MT_POSITION_Y, &e->y_min, &e->y_max,
                         &yres)) {
        error_setg(errp, "trackpad evdev: %s has no multitouch axes", path);
        goto fail;
    }
    hid_trackpad_set_surface(tp,
        xres > 0 ? (int)((int64_t)(e->x_max - e->x_min) * 100 / xres) : 0,
        yres > 0 ? (int)((int64_t)(e->y_max - e->y_min) * 100 / yres) : 0);
    if (grab && ioctl(fd, EVIOCGRAB, 1) < 0) {
        error_setg_errno(errp, errno, "trackpad evdev: cannot grab %s", path);
        goto fail;
    }
    /* Discard state accumulated before we started listening. */
    while (read(fd, ev, sizeof(ev)) > 0) {
    }
    qemu_set_fd_handler(fd, hid_trackpad_evdev_read, NULL, hs);
    tp->evdev = e;
    /* Pick up contacts already down when the fd was opened. */
    evdev_resync(hs);
    evdev_sync(hs);
    return 0;

fail:
    close(fd);
    g_free(e);
    return -1;
}

void hid_trackpad_evdev_reset_tp(HIDTrackpadState *tp)
{
    HIDTrackpadEvdev *e = tp ? tp->evdev : NULL;
    int i;

    if (!e) {
        return;
    }
    memset(e->lift_hold, 0, sizeof(e->lift_hold));
    memset(e->lift_us, 0, sizeof(e->lift_us));
    e->held_ref_valid = false;
    e->session = false;
    e->sync_drop = false;
    e->count_peak = e->count_hold = 0;
    e->gain_cur_x = e->gain_cur_y = 100;
    e->rem_x = e->rem_y = 0;
    e->cinit[0] = e->cinit[1] = false;
    e->in_gesture = false;
    e->prev_cx = e->prev_cy = 0;
    e->cvirt_x = e->cvirt_y = 0;
    e->canchor_x_valid = e->canchor_y_valid = false;
    tp->apple_y_3plus = false;
    for (i = 0; i < HID_TRACKPAD_SLOTS; i++) {
        e->have_raw_x[i] = e->have_raw_y[i] = false;
    }
}

void hid_trackpad_evdev_reset(HIDState *hs)
{
    hid_trackpad_evdev_reset_tp(hs ? hs->tp : NULL);
}

void hid_trackpad_evdev_close(HIDState *hs)
{
    HIDTrackpadState *tp = hs ? hs->tp : NULL;
    HIDTrackpadEvdev *e = tp ? tp->evdev : NULL;
    bool needs_clear = false;
    int i;

    if (!e) {
        return;
    }
    for (i = 0; i < HID_TRACKPAD_SLOTS; i++) {
        if (tp->slot[i].active) {
            needs_clear = true;
            break;
        }
    }
    if (tp->button_left) {
        needs_clear = true;
    }
    qemu_set_fd_handler(e->fd, NULL, NULL, NULL);
    if (e->grab) {
        ioctl(e->fd, EVIOCGRAB, 0);
    }
    close(e->fd);
    g_free(e);
    tp->evdev = NULL;
    if (needs_clear) {
        evdev_reset_slots(hs);
    }
    tp->button_left = false;
    if (tp->pending) {
        hid_trackpad_commit(hs);
    }
}

#else /* !CONFIG_LINUX */

void hid_trackpad_evdev_reset_tp(HIDTrackpadState *tp)
{
    (void)tp;
}

void hid_trackpad_evdev_reset(HIDState *hs)
{
    (void)hs;
}

bool hid_trackpad_evdev_expire_lifts(HIDState *hs)
{
    (void)hs;
    return false;
}

int hid_trackpad_evdev_open(HIDState *hs, const char *path, bool grab,
                            Error **errp)
{
    (void)hs;
    (void)path;
    (void)grab;
    error_setg(errp, "trackpad evdev is only supported on Linux");
    return -1;
}

void hid_trackpad_evdev_close(HIDState *hs)
{
    (void)hs;
}

#endif
